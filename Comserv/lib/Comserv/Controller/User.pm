package Comserv::Controller::User;
use Moose;
use namespace::autoclean;
use Digest::SHA qw(sha256_hex);  # For hashing verification codes; passwords use PBKDF2
use Crypt::URandom ();           # OS CSPRNG for CSRF tokens (never rand())
use Comserv::Util::PasswordHash;
use Comserv::Util::LoginThrottle;
use Comserv::Util::ClientIP;
use Data::Dumper;
use Email::Sender::Simple qw(sendmail);
use Email::Simple;
use Email::Simple::Creator;
use Email::Sender::Transport::SMTP;
use Comserv::Util::UserVerification;
use Comserv::Util::EmailNotification;
use Comserv::Util::AdminAuth;
use Comserv::Util::PointSystem;
use Comserv::Util::UserPreferences;
use JSON qw(encode_json decode_json);
use DateTime;
use DateTime::Format::MySQL;

BEGIN { extends 'Catalyst::Controller'; }
# Apply restrictions to the entire controller
has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

has 'user_verification' => (
    is => 'ro',
    default => sub { Comserv::Util::UserVerification->new }
);

has 'email_notification' => (
    is => 'ro',
    lazy => 1,
    default => sub {
        my $self = shift;
        return Comserv::Util::EmailNotification->new(logging => $self->logging);
    },
);

sub send_error_notification {
    my ($self, $c, $subject, $error_details) = @_;
    
    my $sitename = $c->stash->{SiteName} || 'CSC';
    my $site = $c->model('DBEncy')->resultset('Site')->search({ name => $sitename })->single;
    my $admin_email = ($site && $site->mail_to_admin) ? $site->mail_to_admin : 'helpdesk@computersystemconsulting.ca';
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_error_notification',
        "Sending error notification to admin: $admin_email");
    
    eval {
        $self->email_notification->send_error_notification($c, $admin_email, $subject, $error_details);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_error_notification',
            "Failed to send error notification: $@");
    }
}

sub auto :Private {
    my ($self, $c) = @_;
    return 1;
}

sub login :Local {
    my ($self, $c) = @_;

    # Log login page access
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'login', 'Accessing login page');

    # Determine the page to return to after login.
    # Priority: explicit return_to param > destination param > HTTP Referer > existing session referer > /
    # NOTE: Only overwrite the session referer when we have an explicit value.
    # This ensures a controller that redirects to /user/login without return_to still
    # returns the user to the right place (the session referer set before the redirect).
    # Absolute same-site URLs (Referer header, uri_for/req->uri values passed by
    # controllers that redirect here) are reduced to their local path; anything
    # external, protocol-relative or a login/logout page is rejected.
    my $explicit_return = $self->_safe_return_path($c, scalar($c->req->param('return_to')))
                       || $self->_safe_return_path($c, scalar($c->req->param('destination')))
                       || $self->_safe_return_path($c, delete $c->session->{login_return_path})
                       || $self->_safe_return_path($c, $c->req->referer)
                       || '';

    my @login_patterns = (
        qr{/user/login}, qr{/login}, qr{/do_login},
        qr{/user/register}, qr{/user/do_create_account},
        qr{/user/verify_email}, qr{/user/complete_profile},
    );
    my $is_login_url = sub {
        my $url = shift || '';
        return grep { $url =~ $_ } @login_patterns;
    };

    # Rate-limit failed login attempts per IP
    unless ($self->_check_rate_limit($c, 'login')) {
        $c->res->status(429);
        $c->stash(error_msg => 'Too many login attempts. Please wait 15 minutes and try again.',
                  template  => 'user/login.tt');
        $c->forward($c->view('TT'));
        return;
    }

    if ($explicit_return && !$is_login_url->($explicit_return)) {
        $c->session->{referer} = $explicit_return;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'login',
            "Stored explicit referer in session: $explicit_return");
    } elsif ($c->session->{referer}
             && ($c->session->{referer} = $self->_safe_return_path($c, $c->session->{referer}))) {
        # Keep existing valid session referer (e.g. set by a controller that redirected to login)
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'login',
            "Keeping existing session referer: " . $c->session->{referer});
    } else {
        # No usable referer anywhere — fall back to home page
        $c->session->{referer} = '/';
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'login',
            "No valid referer found, using home page");
    }

    my $referer = $explicit_return || '';

    # Clear any error messages
    $c->stash->{error_msg} = undef;

    # If the user is already logged in, log it but don't redirect
    if ($c->session->{username}) {
        $self->logging->log_with_details(
            $c, 'info', __FILE__, __LINE__, 'login',
            "User already logged in as: " . $c->session->{username} . ", allowing access to login page"
        );
    }

    # Log the referer
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'login', "Referer: $referer");
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'login', "Session referer: " . ($c->session->{referer} || 'undefined'));

    # Store the referer in the stash for the template
    my $return_to = $c->session->{referer} // '';
    $c->stash->{return_to} = $return_to;
    
    # Check if admin access is required (from URL parameter)
    my $admin_required = $c->req->param('admin_required');
    $c->stash->{admin_required} = $admin_required;
    
    # Check if this is coming from an admin area (based on return_to URL)
    my $return_to_admin = ($return_to && $return_to =~ m{/admin/}) || 
                         ($c->session->{referer} && $c->session->{referer} =~ m{/admin/});
    $c->stash->{return_to_admin} = $return_to_admin;
    
    # Display the login form
    $c->stash(template => 'user/login.tt');
    $c->forward($c->view('TT'));
}
# Join the app base and the return path with string concat.
# uri_for() on a path that already contains "?" encodes it as %3F.
sub login_redirect_target {
    my ($self, $base, $redirect_path) = @_;
    $base = '' unless defined $base;
    $base =~ s{/\z}{};
    $redirect_path = '/' unless defined $redirect_path && $redirect_path ne '';
    return $base . $redirect_path;
}

# Return a safe same-site path (path + query) for post-login redirect, or ''.
# Accepts "/path?q" or an absolute URL whose host matches this request's host.
# Rejects external hosts, "//host", backslash/control-char tricks, and auth pages.
sub _safe_return_path {
    my ($self, $c, $url) = @_;
    return '' unless defined $url;
    $url = "$url";
    # Reject control chars (CR/LF/TAB/NUL/DEL) BEFORE trimming so a leading or
    # trailing newline can never be silently dropped and accepted.
    return '' if $url =~ /[\x00-\x1f\x7f]/;
    $url =~ s/^ +| +$//g;
    return '' if $url eq '' || $url =~ /[<>"'\\]/;
    if ($url =~ m{^[a-z][a-z0-9+.\-]*:}i) {
        return '' unless $url =~ m{^https?://([^/?#]+)(.*)\z}i;
        my ($host, $rest) = (lc $1, $2);
        return '' if $host =~ /@/;
        my $req_host = lc(eval { $c->req->uri->host_port } || '');
        my $req_name = lc(eval { $c->req->uri->host } || '');
        (my $bare = $host) =~ s/:\d+\z//;
        return '' unless $host eq $req_host || $bare eq $req_name;
        $url = $rest eq '' ? '/' : $rest;
    }
    return '' unless $url =~ m{^/} && $url !~ m{^//};
    $url =~ s/#.*\z//;
    my ($path) = $url =~ m{^([^?]*)};
    # Percent-decoded view: encoded CR/LF/control/backslash or an encoded "//"
    # prefix is refused, and encoded spellings of the login pages count as loops.
    my $dpath = $path;
    $dpath =~ s/%([0-9a-fA-F]{2})/chr(hex($1))/ge;
    return '' if $dpath =~ /[\x00-\x1f\x7f\\]/ || $dpath =~ m{^//};
    $path = $dpath;
    return '' if $path =~ m{^/(?:user/(?:login|do_login|logout|register|do_create_account|verify_email|complete_profile|forgot_password|reset_password)|login|logout|do_login)(?:/|\z)}i;
    return $url;
}

sub do_login :Local {
    my ($self, $c) = @_;

    # Check if logging is available
    if (not $self->logging || not $self->logging->can('log_with_details')) {
        print STDERR "ERROR: Logging object or method `log_with_details` is missing in User controller\n";
    }

    # Start login process
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login', 'Login process initiated.');
    
    # Add debug information about the request
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login', 
        "Request URI: " . $c->req->uri . ", Method: " . $c->req->method);

    # Check if the user is already logged in
    if ($c->session->{username}) {
        $self->logging->log_with_details(
            $c, 'info', __FILE__, __LINE__, 'do_login',
            "User already logged in as: " . $c->session->{username} . ", proceeding with login"
        );
        # Do not automatically clear session here; allow re-login flow to re-authenticate cleanly
        # If you want to force re-auth, uncomment the next line
        # $c->session({});
    }

    # Check if the request method is POST
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'do_login',
        "Request method: " . $c->req->method
    );

    # If this is a GET request, redirect to the login page
    if ($c->req->method eq 'GET') {
        $self->logging->log_with_details(
            $c, 'info', __FILE__, __LINE__, 'do_login',
            "GET request to do_login, redirecting to login page"
        );
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Get user input — password field also accepts a 6-digit verification code
    my $username   = $c->req->body_parameters->{username} || $c->req->param('username') || '';
    my $credential = $c->req->body_parameters->{password} || $c->req->param('password') || '';
    $credential =~ s/\s+//g;

    # Failed-login throttle: per client IP + account (block, max 15 min), per IP
    # across accounts (block, max 15 min), per account across IPs (short delay
    # only - never a block, so the owner/admin cannot be locked out).
    # The IP comes from Comserv::Util::ClientIP: $c->req->address (already set by
    # the psgi's trusted-proxy ReverseProxy), and CF-Connecting-IP / X-Forwarded-For
    # only when that address is itself a trusted proxy - a client that reaches the
    # port directly cannot pick its own throttle bucket with a header.
    # The account is keyed by user id when the name/e-mail resolves to a user.
    my $throttle    = $self->_login_throttle($c);
    my $throttle_ip = Comserv::Util::ClientIP->from_c($c);
    my $acct_id     = $self->_throttle_account($c, $username);
    my $thr = $throttle->check_login($throttle_ip, $acct_id);
    if ($thr->{store_error}) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
            "Login throttle storage unavailable (failing open): " . substr($thr->{store_error}, 0, 200));
    }
    if ($thr->{action} eq 'block') {
        my $mins = int(($thr->{retry_after} + 59) / 60);
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
            "AUDIT: Login throttled ip=$throttle_ip acct_key=" . $throttle->account_key($acct_id)
            . " rule=$thr->{reason} retry_after=$thr->{retry_after}s");
        $c->res->status(429);
        $c->res->header('Retry-After' => $thr->{retry_after});
        $c->stash(error_msg => "Too many failed login attempts. Please wait $mins minute" . ($mins == 1 ? '' : 's')
                             . " and try again, or use a different network.",
                  prefill_username => $username,
                  template  => 'user/login.tt');
        $c->forward($c->view('TT'));
        return;
    }
    $throttle->apply_delay($thr) if $thr->{action} eq 'delay';

    # Determine whether the credential is a 6-digit verification code or a password
    my $password          = ($credential =~ /^\d{6}$/) ? '' : $credential;
    my $verification_code = ($credential =~ /^\d{6}$/) ? $credential : '';

    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'do_login',
        "Attempting login for username: $username"
    );

    # Get redirect path
    # Check for return_to parameter first (highest priority)
    my $return_to = $c->req->param('return_to');
    my $redirect_path;
    
    if ($return_to) {
        # Validate return_to is a same-site local path to prevent open redirect
        $redirect_path = $self->_safe_return_path($c, $return_to)
                      || $self->_safe_return_path($c, $c->session->{referer})
                      || '/';
        $self->logging->log_with_details(
            $c, 'info', __FILE__, __LINE__, 'do_login',
            "Using return_to parameter for redirect: $redirect_path"
        );
    } else {
        $redirect_path = $self->_safe_return_path($c, $c->session->{referer}) || '/';
        $self->logging->log_with_details(
            $c, 'info', __FILE__, __LINE__, 'do_login',
            "Using session referer for redirect: $redirect_path"
        );
    }

    # Ensure we're not redirecting back to the login page
    if ($redirect_path =~ m{/user/login} || $redirect_path =~ m{/login} || $redirect_path =~ m{/do_login}) {
        $redirect_path = '/';
        $self->logging->log_with_details(
            $c, 'info', __FILE__, __LINE__, 'do_login',
            "Avoiding redirect to login page, using home page instead"
        );
    }
    
    # Store the redirect path for debugging
    # Ensure debug_msg is always an array
    $c->stash->{debug_msg} = [] unless ref $c->stash->{debug_msg} eq 'ARRAY';
    push @{$c->stash->{debug_msg}}, "Redirect path: $redirect_path";
    $self->logging->log_with_details(
        $c, 'debug', __FILE__, __LINE__, 'do_login',
        "Final redirect path: $redirect_path"
    );

    # Manual authentication to bypass Catalyst auth system issues
    my $user;
    eval {
        # Check if input contains '@' to determine if it's email or username
        if ($username =~ /@/) {
            # Lookup by email
            $user = $c->model('DBEncy::User')->find({ email => $username });
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login', 
                "Manual user lookup by email for '$username': " . (defined $user ? "found" : "not found"));
        } else {
            # Lookup by username
            $user = $c->model('DBEncy::User')->find({ username => $username });
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login', 
                "Manual user lookup by username for '$username': " . (defined $user ? "found" : "not found"));
        }
    };
    
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_login',
            "Error during manual user lookup: $@");
        $c->flash->{error_msg} = 'Database error occurred. Please try again later.';
        $c->res->redirect($c->uri_for('/user/login'));
        return;
    }
    
    # Verification code auth path (admin-invited users with pending_setup status)
    if ($verification_code =~ /^\d{6}$/) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
            "Verification code login attempt for '$username'");

        unless ($user) {
            $throttle->record_failure($throttle_ip, $acct_id);
            $c->flash->{error_msg} = 'Invalid email or username.';
            $c->res->redirect($c->uri_for('/user/login'));
            return;
        }

        my $code_hash = sha256_hex($verification_code);
        my $code_rec;
        eval {
            $code_rec = $user->verification_codes->search({
                code_hash   => $code_hash,
                verified_at => undef,
            })->first;
        };

        if ($code_rec && !$self->user_verification->is_expired($code_rec)) {
            my $status = $user->status || '';

            if ($status eq 'pending_setup') {
                $c->session->{setup_email} = $user->email;
                my $setup_url = (!$user->username)
                    ? $c->uri_for('/user/complete_username_setup', { email => $user->email })
                    : $c->uri_for('/user/complete_password_setup',  { email => $user->email });
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                    "Valid code for pending_setup user '" . ($user->email||'') . "', redirecting to setup");
                $c->res->redirect($setup_url);
                return;

            } elsif ($status eq 'pending_verification') {
                $c->session->{verification_user_id} = $user->id;
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                    "Valid code for pending_verification user '" . ($user->email||'') . "', redirecting to complete_profile");
                $c->res->redirect($c->uri_for('/user/complete_profile'));
                return;

            } else {
                $c->flash->{error_msg} = 'Your account is already active. Please log in with your password.';
                $c->res->redirect($c->uri_for('/user/login'));
                return;
            }
        } else {
            $throttle->record_failure($throttle_ip, $acct_id);
            my $user_status = $user->status || '';
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                "Invalid or expired verification code for '$username' (status=$user_status)");

            my $is_expired = $code_rec ? $self->user_verification->is_expired($code_rec) : 0;
            my $err = $is_expired
                ? 'Your verification code has expired.'
                : 'That verification code is not valid.';

            $c->stash(
                error_msg                => "$err You can request a new code to be sent to your email.",
                show_resend_verification => 1,
                prefill_username         => $username,
                template                 => 'user/login.tt',
            );
            $c->forward($c->view('TT'));
            return;
        }
    }

    # Check if user exists and password is correct
    if ($user && $user->check_password($password)) {
        # Successful authentication clears the rate-limit counter for this
        # account / IP pair.
        $self->_record_login_success($c, $username);

        # Check if account is suspended
        if ($user->status && $user->status eq 'suspended') {
            my $susp_ip = $throttle_ip;
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                "AUDIT: Login denied user_id=" . $user->id . " username='$username' ip=$susp_ip reason=account_suspended");
            $c->flash->{error_msg} = 'Your account has been suspended. Please contact an administrator.';
            $c->res->redirect($c->uri_for('/user/login'));
            return;
        }
        # Manual authentication successful
        my $client_ip = $throttle_ip;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login', 
            "AUDIT: Login success user_id=" . $user->id . " username='$username' ip=$client_ip");

        # Correct credentials: clear the failure counter for this IP + account.
        $throttle->record_success($throttle_ip, $acct_id);

        # Upgrade a legacy unsalted SHA-256 hash to PBKDF2 now that the plain
        # password is known to be correct. PBKDF2 hashes are left untouched.
        if (Comserv::Util::PasswordHash->needs_upgrade($user->password)) {
            eval { $user->update({ password => $self->hash_password($password) }) };
            if ($@) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                    "Password hash upgrade failed for user_id=" . $user->id);
            } else {
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                    "Password hash upgraded to PBKDF2 for user_id=" . $user->id);
            }
        }

        # Auto-activate pre-existing accounts that lack a status (created before the status column)
        # or accounts stuck in pending_verification that somehow still have a correct password
        my $acct_status = $user->status || '';
        if ($acct_status eq '' || $acct_status eq 'pending_verification') {
            eval {
                my $now_str = DateTime->now->strftime('%Y-%m-%d %H:%M:%S');
                $user->update({
                    status => 'active',
                    email_verified_at => $now_str,
                });
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                    "Auto-activated account user_id=" . $user->id . " (was: '" . ($acct_status||'NULL') . "')");
            };
            if ($@) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                    "Could not auto-activate account: $@");
            }
        }

        # Rotate the session ID on successful login to discard any stale/corrupted
        # pre-login session data and prevent session fixation attacks.
        eval { $c->change_session_id() };
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
            "Session rotated for user '$username'" . ($@ ? " (change_session_id not available: $@)" : ''));

        # Store additional session data for backward compatibility
        $c->session->{username} = $user->username;
        $c->session->{user_id}  = $user->id;

        # Lock the login's own site into the session ("Shanta" login -> site
        # Shanta) only on a shared or unmapped host. A specific public domain
        # keeps the host's site; the lock would otherwise replace 3d.usbm.ca
        # with site Shanta for the rest of the session.
        my $req_host = eval { $c->req->uri->host };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_login',
                "Login host read failed: $@");
            $req_host = '';
        }
        $req_host = '' unless defined $req_host;
        my $host_site = '';
        my $specific = 0;
        eval {
            require Comserv::Controller::Root;
            if (!Comserv::Controller::Root::_is_shared_host($req_host)) {
                my $sd = $c->model('Site')->get_site_domain($c, $req_host);
                if ($sd) {
                    my $site = $c->model('Site')->get_site_details($c, $sd->site_id);
                    if ($site && defined $site->name && $site->name ne '') {
                        $specific = 1;
                        $host_site = $site->name;
                    }
                }
            }
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_login',
                "Login host-site check failed: $@");
        }
        if ($specific) {
            $c->session->{SiteName} = $host_site;
            $c->stash->{SiteName}   = $host_site;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                "Login on $req_host keeps host site $host_site");
        } else {
            eval {
                my $dbh = $c->model('DBEncy')->storage->dbh;
                my ($own) = $dbh->selectrow_array(
                    "SELECT s.name FROM sites s JOIN user_site_roles usr ON usr.site_id = s.id
                      WHERE usr.user_id = ? AND LOWER(s.name) = LOWER(?)
                        AND (usr.is_active IS NULL OR usr.is_active = 1)
                      LIMIT 1",
                    undef, $user->id, $user->username
                );
                $c->session->{site_locked} = 1;    # decided at login; don't keep re-deciding
                if ($own) {
                    my $prev = $c->session->{SiteName} // '';
                    if (lc $prev ne lc $own) {
                        $c->session->{SiteName} = $own;
                        $c->stash->{SiteName}   = $own;
                        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                            "Login site locked to '$own' (host had '$prev')");
                    }
                } else {
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                        "No site named after user '$username'; keeping host site '"
                        . ($c->session->{SiteName} // '') . "'");
                }
            };
            if ($@) {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_login',
                    "Login site lock failed: $@");
            }
        }
        $c->session->{first_name} = $user->first_name if $user->can('first_name');
        $c->session->{last_name}  = $user->last_name if $user->can('last_name');
        $c->session->{email}    = $user->email if $user->can('email');

        # Handle roles - parse string format to array for template compatibility
        my $roles = $user->roles;
        
        # Debug: Log the raw roles from database
        $self->logging->log_with_details(
            $c, 'info', __FILE__, __LINE__, 'do_login',
            "Raw roles from database for user '$username': " . (defined $roles ? "'$roles'" : 'undefined')
        );
        
        if (defined $roles && !ref $roles) {
            # If roles is a string, split by comma and clean up whitespace
            if ($roles =~ /,/) {
                $roles = [ map { s/^\s+|\s+$//g; $_ } split /,/, $roles ];
            } else {
                # Single role as string
                $roles = [ $roles ];
            }
        } elsif (ref $roles eq 'ARRAY') {
            # Already an array, keep as is
            # This branch exists for future compatibility
        } else {
            # Undefined or invalid, default to normal role
            $self->logging->log_with_details(
                $c, 'warn', __FILE__, __LINE__, 'do_login',
                "User '$username' has invalid or missing roles. Defaulting to ['normal']."
            );
            $roles = ['normal'];
        }

        # Log the roles before assigning to session
        my $roles_debug = ref($roles) eq 'ARRAY' ? join(', ', @$roles) : $roles;
        $self->logging->log_with_details(
            $c, 'info', __FILE__, __LINE__, 'do_login',
            "Setting roles in session: $roles_debug"
        );
        
        # Merge site-specific roles from UserSiteRole table.
        # A user may be a site admin without having 'admin' in the global roles column.
        my $login_sitename = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
        eval {
            my $site_obj = $c->model('DBEncy')->resultset('Site')->search({ name => $login_sitename })->single;
            if ($site_obj) {
                my @site_role_rows = $c->model('DBEncy')->resultset('UserSiteRole')->search({
                    user_id   => $user->id,
                    site_id   => $site_obj->id,
                    is_active => 1,
                })->all;
                if (@site_role_rows) {
                    my %existing = map { lc($_) => 1 } @$roles;
                    my @added;
                    for my $sr (@site_role_rows) {
                        my $r = lc($sr->role);
                        unless ($existing{$r}) {
                            push @$roles, $r;
                            $existing{$r} = 1;
                            push @added, $r;
                        }
                    }
                    if (@added) {
                        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                            "Merged site roles for '$login_sitename': " . join(', ', @added));
                    }
                }
            }
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                "Could not merge UserSiteRole for '$login_sitename': $@");
        }

        # Assign roles to session (no hard-coded username-based tweaks)
        $c->session->{roles}    = $roles;
        $c->session->{is_admin} = (grep { lc($_) eq 'admin' } @$roles) ? 1 : 0;

        # NEW: Check if we need to auto-assign WorkshopLeader role based on return_to
        if ($return_to && $return_to =~ m{/workshop/add}) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                "Detected workshop add redirect, ensuring workshop_leader role for user '" . ($user->username||'') . "'");
            
            my @current_roles = @$roles;
            unless (grep { $_ eq 'workshop_leader' } @current_roles) {
                push @current_roles, 'workshop_leader';
                my $roles_str = join(',', @current_roles);
                eval {
                    $user->update({ roles => $roles_str });
                    $c->session->{roles} = \@current_roles;
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login',
                        "Auto-assigned workshop_leader role to user '" . ($user->username||'') . "'");
                };
                if ($@) {
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_login',
                        "Failed to auto-assign workshop_leader role: $@");
                }
            }
        }
        
        # Auto-assign "helpdesk" staff role for the official support bot (helpdesksupport / helpdesk@computersystemconsulting.ca).
        # Gives the bot full HelpDesk staff access (queues, create_todo/escalate, admin views) vs normal/member (own tickets).
        my %helpdesk_bots = map { $_ => 1 } qw(helpdesksupport helpdesk);
        my $user_email = lc( $user->email || "" );
        if ( $helpdesk_bots{ lc($username) } || $user_email eq 'helpdesk@computersystemconsulting.ca' ) {
            my @current_roles = @$roles;
            unless ( grep { lc($_) eq "helpdesk" } @current_roles ) {
                push @current_roles, "helpdesk";
                my $roles_str = join(",", @current_roles);
                eval {
                    $user->update({ roles => $roles_str });
                    $c->session->{roles} = \@current_roles;
                    $self->logging->log_with_details($c, "info", __FILE__, __LINE__, "do_login",
                        "Auto-assigned helpdesk staff role to bot $username / $user_email");
                };
                if ($@) {
                    $self->logging->log_with_details($c, "error", __FILE__, __LINE__, "do_login",
                        "Failed to auto-assign helpdesk role: $@");
                }
            }
        }

        # Log the final roles
        $roles_debug = ref($roles) eq 'ARRAY' ? join(', ', @$roles) : $roles;
        $self->logging->log_with_details(
            $c, 'info', __FILE__, __LINE__, 'do_login',
            "Final roles in session: $roles_debug"
        );
    } else {
        # Authentication failed — count it for the throttle (never log the password)
        $throttle->record_failure($throttle_ip, $acct_id);

        # Determine the specific reason for better UX
        my $fail_ip  = $throttle_ip;
        my $sitename = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';

        my %fail_stash = (prefill_username => $username, template => 'user/login.tt');

        if ($user) {
            my $user_status = $user->status || '';

            if ($user_status eq 'pending_verification') {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                    "AUDIT: Login denied user_id=" . $user->id . " ip=$fail_ip reason=pending_verification");
                $fail_stash{error_msg}                = 'Your account has not been verified yet. Your verification code may have expired — you can request a new one below.';
                $fail_stash{show_resend_verification} = 1;

            } elsif ($user_status eq 'pending_setup') {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                    "AUDIT: Login denied user_id=" . $user->id . " ip=$fail_ip reason=pending_setup");
                $fail_stash{error_msg}                = 'Your account setup is incomplete. Please check your invitation email for a 6-digit code and enter it in the password field, or request a new code below.';
                $fail_stash{show_resend_verification} = 1;

            } else {
                my $has_site_access = 0;
                eval {
                    my $site = $c->model('DBEncy')->resultset('Site')->search({ name => $sitename })->single;
                    if ($site) {
                        $has_site_access = $c->model('DBEncy')->resultset('UserSiteRole')->search({
                            user_id => $user->id,
                            site_id => $site->id,
                        })->count;
                    } else {
                        $has_site_access = 1;
                    }
                };

                if (!$has_site_access) {
                    $fail_stash{error_msg} = "You do not currently have access to $sitename. Please contact the site administrator to request access.";
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                        "AUDIT: Login denied user_id=" . $user->id . " username='" . ($user->username||'') . "' ip=$fail_ip reason=no_site_access sitename=$sitename");
                    eval {
                        my $site_obj = $c->model('DBEncy')->resultset('Site')->search({ name => $sitename })->single;
                        my $admin_email = ($site_obj && $site_obj->mail_to_admin)
                            ? $site_obj->mail_to_admin
                            : 'helpdesk@computersystemconsulting.ca';
                        my $display_name = ($user->first_name || '') . ' ' . ($user->last_name || '');
                        $display_name =~ s/^\s+|\s+$//g;
                        $display_name ||= $user->username || $user->email || 'unknown';
                        $self->email_notification->send_error_notification($c, $admin_email,
                            "Login attempt — no $sitename access",
                            "A registered user attempted to log in to $sitename but does not have site access.\n\n"
                            . "User: $display_name\nEmail: " . ($user->email || 'N/A')
                            . "\nUsername: " . ($user->username || 'N/A')
                            . "\nIP Address: $fail_ip\n\n"
                            . "If this person should have access, grant it via the Admin User Management screen."
                        );
                    };
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                        "Could not send no-site-access notification: $@") if $@;

                } else {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                        "AUDIT: Login failed user_id=" . $user->id . " ip=$fail_ip reason=wrong_password sitename=$sitename");
                    $fail_stash{error_msg}              = 'Invalid password. If you have forgotten your password, you can reset it below.';
                    $fail_stash{show_forgot_password}   = 1;
                    $self->_record_login_failure($c, $username);
                }
            }
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_login',
                "AUDIT: Login failed username='$username' ip=$fail_ip reason=user_not_found");
            $fail_stash{error_msg} = 'Invalid username or password.';
            $self->_record_login_failure($c, $username);
        }

        $c->stash(%fail_stash);
        $c->forward($c->view('TT'));
        return;
    }

    # Set a success message in the flash
    $c->flash->{success_msg} = "Login successful. Welcome, $username!";

    # Store the redirect path in the flash for debugging
    $c->flash->{debug_msg} = "Redirecting to: $redirect_path";
    
    # We're keeping the referer in case we need it again
    # but we'll store the current redirect path to avoid loops
    $c->session->{last_redirect} = $redirect_path;

    # Log the redirect
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'do_login',
        "Redirecting user '$username' to: $redirect_path");

    # After successful login, redirect to the appropriate page
    # No need for a template here as this is an action, not a route
    # Normalize and redirect
    if ($redirect_path =~ /^\// && $redirect_path !~ /^https?:\/\//i) {
        # uri_for() treats its argument as a path, so a "?" in a return path
        # (e.g. /todo/details?record_id=N) became %3F and the target 404ed.
        # Build the URL from the app base + the already sanitised local path
        # (_safe_return_path guarantees a single leading "/", no "//").
        my $login_target = $self->login_redirect_target($c->uri_for('/'), $redirect_path);
        $c->res->redirect($login_target);
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_login', "Redirecting after login to: $login_target");
    } else {
        $c->res->redirect($redirect_path);
    }
    return;
}
# All new/changed passwords are PBKDF2 (see Comserv::Util::PasswordHash).
# Legacy SHA-256 hashes are only ever READ, never written.
sub hash_password {
    my ($self, $password) = @_;
    return Comserv::Util::PasswordHash->hash($password);
}

# Rate-limit failed login attempts (session-level backup used when the login
# form itself is shown). The authoritative limiter is
# Comserv::Util::LoginThrottle on do_login:
#   - 5 failures from one IP on one account block that IP for up to 15 minutes.
#   - Failures across all IPs on one account add a short soft delay (0.2 s,
#     hard cap 0.25 s) — never a multi-second sleep, so a worker is never parked.
#   - 30 failures from one IP across accounts block that IP for up to 15 minutes.
#   - Admins can always log in from an unblocked IP.
#   - A successful login clears the counters for that account/IP pair.
# This session store is kept as a backup because it does not depend on
# system_log; it uses the same trusted-proxy-aware client IP as LoginThrottle
# (Comserv::Util::ClientIP). The previous 2-second-per-failure sleep was dropped.
sub _check_rate_limit {
    my ($self, $c, $type) = @_;

    my $ip       = Comserv::Util::ClientIP->from_c($c);
    my $username = '';
    if ($type && $type eq 'login') {
        $username = $c->req->param('username') // '';
    }
    my $now    = time();
    my $window = 15 * 60; # 15 minutes

    $c->session->{_login_failures} ||= [];
    my @failures = grep { $now - ($_->{time} // 0) < $window }
                   @{$c->session->{_login_failures}};

    # IP-level block: 30 failures from this IP across all accounts
    my $ip_failures = grep { ($_->{ip} // '') eq $ip } @failures;
    if ($ip_failures >= 30) {
        return 0;
    }

    # If we have a username, apply account-level rules
    if ($username) {
        # Admin bypass: admins may log in from an unblocked IP even if the
        # account-level rules would otherwise apply.
        my $is_admin_user = 0;
        eval {
            my $u = $c->model('DBEncy::User')->find({ username => $username });
            if ($u && $u->roles) {
                my $roles = $u->roles;
                $is_admin_user = 1 if grep { lc($_) eq 'admin' || lc($_) eq 'site_admin' }
                                      (ref $roles eq 'ARRAY' ? @$roles : split /,\s*/, $roles);
            }
        };

        unless ($is_admin_user) {
            # Account + IP block: 5 failures from this IP on this account
            my $account_ip_failures = grep {
                ($_->{ip} // '') eq $ip && ($_->{username} // '') eq $username
            } @failures;
            if ($account_ip_failures >= 5) {
                return 0;
            }
            # Account-level delay lives in LoginThrottle (0.2 s cap), not here.
        }
    }

    $c->session->{_login_failures} = \@failures;
    return 1;
}

sub _record_login_failure {
    my ($self, $c, $username) = @_;
    my $ip = Comserv::Util::ClientIP->from_c($c);
    push @{$c->session->{_login_failures} ||= []}, {
        ip       => $ip,
        username => $username // '',
        time     => time(),
    };
}

sub _record_login_success {
    my ($self, $c, $username) = @_;
    return unless $username;
    my $ip = Comserv::Util::ClientIP->from_c($c);
    my @remaining = grep {
        !(($_->{ip} // '') eq $ip && ($_->{username} // '') eq $username)
    } @{$c->session->{_login_failures} || []};
    $c->session->{_login_failures} = \@remaining;
}

sub logout :Local {
    my ($self, $c) = @_;

    # Store the current URL before logout
    my $current_url = $c->req->referer || $c->uri_for('/');

    # Log the logout action with the current URL
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
        "User '" . ($c->session->{username} || 'unknown') . "' logging out, current URL: $current_url");

    # Get username before clearing session (for the success message)
    my $username = '';
    if ($c->user_exists && $c->user && $c->user->can('username')) {
        $username = $c->user->username;
    } elsif ($c->session->{username}) {
        $username = $c->session->{username};
    } else {
        $username = 'Guest';
    }

    # Store important site information before clearing the session
    my $site_name = $c->session->{SiteName} || '';
    my $theme_name = $c->session->{theme_name} || '';
    my $controller_name = $c->session->{ControllerName} || '';

    # Log the site information we're preserving
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
        "Preserving site info: SiteName=$site_name, theme=$theme_name, controller=$controller_name");

    # Logout from Catalyst authentication system
    if ($c->user_exists) {
        $c->logout;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
            "User logged out from Catalyst auth system");
    }

    # Properly delete the session (instead of just emptying it)
    $c->delete_session("User logged out");

    # Create a new session with minimal required data
    $c->session->{SiteName} = $site_name if $site_name;
    $c->session->{theme_name} = $theme_name if $theme_name;
    $c->session->{ControllerName} = $controller_name if $controller_name;

    # Set a success message
    $c->flash->{success_msg} = "You have been successfully logged out.";

    # Log the session deletion
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
        "Session deleted for user '$username'. New session ID: " . $c->sessionid);

    # Check if the current page is accessible to non-logged-in users
    # List of public pages that don't require login
    my @public_pages = (
        qr{^/Documentation},  # Documentation pages
        qr{^/$},              # Home page
        qr{^/about},          # About page
        qr{^/contact},        # Contact page
        qr{^/user/login},     # Login page
        qr{^/user/create_account}, # Registration page
        qr{^/mcoop},          # MCoop pages
        qr{^/csc},            # CSC pages
        qr{^/usbm},           # USBM pages
        qr{^/forager},        # Forager pages
        qr{^/ve7tit},         # Ve7tit pages
    );

    # Check if current URL is in the public pages list
    my $is_public = 0;
    foreach my $pattern (@public_pages) {
        if ($current_url =~ $pattern) {
            $is_public = 1;
            last;
        }
    }

    # Log the decision
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
        "URL $current_url is " . ($is_public ? "public" : "not public"));

    # Determine the redirect URL
    my $redirect_url;

    # Log all the information we have for debugging
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'logout',
        "Current URL: $current_url, SiteName: $site_name, Controller: $controller_name");

    # First, try to extract the site from the current URL
    my $site_from_url = '';
    if ($current_url =~ m{^/([^/]+)}) {
        $site_from_url = $1;
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'logout',
            "Extracted site from URL: $site_from_url");
    }

    # Check if the site from URL is a valid controller
    my $site_controller_exists = 0;
    if ($site_from_url) {
        eval {
            my $controller = $c->controller(ucfirst($site_from_url));
            $site_controller_exists = 1 if $controller;
        };
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'logout',
            "Site controller exists: " . ($site_controller_exists ? "Yes" : "No"));
    }

    if ($is_public) {
        # If the current page is public, stay on it
        $redirect_url = $current_url;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
            "Redirecting to current public page: $redirect_url");
    } elsif ($site_controller_exists) {
        # If we extracted a valid controller from the URL, use that
        $redirect_url = $c->uri_for("/$site_from_url");
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
            "Redirecting to site from URL: $redirect_url");
    } elsif ($controller_name && $controller_name ne 'Root') {
        # If we have a site-specific controller in the session, redirect to its home page
        $redirect_url = $c->uri_for("/$controller_name");
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
            "Redirecting to site controller from session: $redirect_url");
    } elsif ($site_name && $site_name ne 'none') {
        # Try to use the site name as a fallback
        $redirect_url = $c->uri_for("/" . lc($site_name));
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
            "Redirecting to site from SiteName: $redirect_url");
    } else {
        # Default to the root home page as a last resort
        $redirect_url = $c->uri_for('/');
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'logout',
            "Redirecting to default home page: $redirect_url");
    }

    # Perform the redirect
    $c->response->redirect($redirect_url);
    return;
}

sub profile :Local {
    my ($self, $c) = @_;

    # Check if user is logged in
    unless ($c->session->{username}) {
        $c->flash->{error_msg} = "You must be logged in to view your profile.";
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Log the profile access
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'profile',
        "User '" . $c->session->{username} . "' accessing profile");

    # Get user data from database
    my $user = $c->model('DBEncy::User')->find({ username => $c->session->{username} });

    unless ($user) {
        $c->flash->{error_msg} = "User not found in database. Please log in again.";
        $c->session({});  # Clear session
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Load site roles with role names (with error handling)
    my @site_roles = ();
    eval {
        if ($user->can('user_site_roles')) {
            my $user_site_roles_rs = $user->user_site_roles;
            if ($user_site_roles_rs && ref($user_site_roles_rs)) {
                while (my $usr = $user_site_roles_rs->next) {
                    eval {
                        my $role_name = $usr->role || 'Unknown';
                        my $site_name = 'Unknown';
                        if ($usr->site_id) {
                            my $site = $c->model('DBEncy')->resultset('Site')->find($usr->site_id);
                            $site_name = $site ? $site->name : "site#" . $usr->site_id;
                        }
                        push @site_roles, {
                            sitename  => $site_name,
                            role_name => $role_name,
                        };
                    };
                    if ($@) {
                        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'profile',
                            "Error loading individual site role: $@");
                    }
                }
            }
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'profile',
            "Error loading site roles: $@");
    }

    # Prepare user data for display
    my $user_data = {
        username => $user->username || '',
        first_name => $user->first_name || '',
        last_name => $user->last_name || '',
        email => $user->email || '',
        roles => $c->session->{roles} || [],
        status => $user->status || 'active',
        site_roles => \@site_roles,
    };

    # Set template and stash data
    $c->stash(
        user => $user_data,
        template => 'user/profile.tt'
    );

    $c->forward($c->view('TT'));
}

sub settings :Local {
    my ($self, $c) = @_;

    # Check if user is logged in
    unless ($c->session->{username}) {
        $c->flash->{error_msg} = "You must be logged in to access account settings.";
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Log the settings access
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'settings',
        "User '" . $c->session->{username} . "' accessing account settings");

    # Get user data from database
    my $user = $c->model('DBEncy::User')->find({ username => $c->session->{username} });

    unless ($user) {
        $c->flash->{error_msg} = "User not found in database. Please log in again.";
        $c->session({});  # Clear session
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Dashboard cards (Dec 8 2026, todo #2991): sites/roles and the user's own
    # Nextcloud link. Each block fails soft so the profile form always shows.
    my @site_roles;
    eval {
        my $rs = $user->can('user_site_roles') ? $user->user_site_roles : undef;
        while ($rs && (my $usr = $rs->next)) {
            my $site = $usr->site_id ? $c->model('DBEncy')->resultset('Site')->find($usr->site_id) : undef;
            push @site_roles, { sitename => ($site ? $site->name : 'site#' . ($usr->site_id // '?')), role_name => ($usr->role || 'Unknown') };
        }
        1;
    } or $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'settings', "Site roles not loaded: $@");
    my $nc = eval { $c->controller('UserNextcloud')->dashboard_data($c, $user) };
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'settings', "Nextcloud card not loaded: $@") unless $nc;

    # Set template and stash data
    $c->stash(
        user => {
            username => $user->username,
            first_name => $user->first_name,
            last_name => $user->last_name,
            email => $user->email,
            email_notifications => eval { $user->email_notifications } || 0,
            roles => $c->session->{roles} || [],
        },
        site_roles   => \@site_roles,
        nextcloud    => $nc || { error => 'Nextcloud status could not be loaded.' },
        account_csrf => eval { $c->controller('UserNextcloud')->csrf_token($c) } || '',
        template => 'user/settings.tt'
    );

    $c->forward($c->view('TT'));
}

sub update_settings :Local {
    my ($self, $c) = @_;
    # Check if user is logged in
    unless ($c->session->{username}) {
        $c->flash->{error_msg} = "You must be logged in to update settings.";
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Log the update attempt
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_settings',
        "User '" . $c->session->{username} . "' attempting to update settings");

    # Get user data from database
    my $user = $c->model('DBEncy::User')->find({ username => $c->session->{username} });

    unless ($user) {
        $c->flash->{error_msg} = "User not found in database. Please log in again.";
        $c->session({});  # Clear session
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Get form data
    my $first_name = $c->req->params->{first_name};
    my $last_name = $c->req->params->{last_name};
    my $email = $c->req->params->{email};
    my $theme = $c->req->params->{theme} || 'default';
    my $email_notifications = $c->req->params->{email_notifications} ? 1 : 0;
    my $debug_mode = $c->req->params->{debug_mode} ? 1 : 0;

    # Validate input
    unless ($first_name && $last_name && $email) {
        $c->flash->{error_msg} = "First name, last name, and email are required fields.";
        $c->response->redirect($c->uri_for('/user/settings'));
        return;
    }

    # Validate email format
    unless ($email =~ /^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$/) {
        $c->flash->{error_msg} = "Invalid email format.";
        $c->response->redirect($c->uri_for('/user/settings'));
        return;
    }

    # Update user in database
    eval {
        my $updates = {
            first_name => $first_name,
            last_name => $last_name,
            email => $email,
        };
        $updates->{email_notifications} = $email_notifications if eval { $user->can('email_notifications') };
        $user->update($updates);
    };

    if ($@) {
        # Log the error
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_settings',
            "Error updating user settings: $@");

        $c->flash->{error_msg} = "An error occurred while updating your settings. Please try again.";
        $c->response->redirect($c->uri_for('/user/settings'));
        return;
    }

    # Update session data
    $c->session->{first_name} = $first_name;
    $c->session->{last_name} = $last_name;
    $c->session->{email} = $email;
    $c->session->{theme_name} = $theme;
    $c->session->{debug_mode} = $debug_mode;

    my $settings_ip = $c->req->address || 'unknown';
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_settings',
        "AUDIT: Profile updated user_id=" . ($c->session->{user_id} || 'unknown') . " username='" . $c->session->{username} . "' ip=$settings_ip changes=first_name,last_name,email");

    # Set success message and redirect
    $c->flash->{success_msg} = "Your settings have been updated successfully.";
    $c->response->redirect($c->uri_for('/user/profile'));
    return;
}

sub change_password :Local {
    my ($self, $c) = @_;

    # Check if user is logged in
    unless ($c->session->{username}) {
        $c->flash->{error_msg} = "You must be logged in to change your password.";
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Log the page access
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'change_password',
        "User '" . $c->session->{username} . "' accessing change password page");

    # Display the change password form
    $c->stash(template => 'user/change_password.tt');
    $c->forward($c->view('TT'));
}

sub do_change_password :Local {
    my ($self, $c) = @_;
    # Check if user is logged in
    unless ($c->session->{username}) {
        $c->flash->{error_msg} = "You must be logged in to change your password.";
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Log the password change attempt
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_change_password',
        "User '" . $c->session->{username} . "' attempting to change password");

    # Get user data from database
    my $user = $c->model('DBEncy::User')->find({ username => $c->session->{username} });

    unless ($user) {
        $c->flash->{error_msg} = "User not found in database. Please log in again.";
        $c->session({});  # Clear session
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    # Get form data
    my $current_password = $c->req->params->{current_password};
    my $new_password = $c->req->params->{new_password};
    my $new_password_confirm = $c->req->params->{new_password_confirm};

    # Validate input
    unless ($current_password && $new_password && $new_password_confirm) {
        $c->stash(
            error_msg => 'All password fields are required.',
            template => 'user/change_password.tt'
        );
        return;
    }

    # Validate current password
    unless ($user->check_password($current_password)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_change_password',
            "User '" . $c->session->{username} . "' entered incorrect current password");
        $c->stash(
            error_msg => 'Current password is incorrect.',
            template => 'user/change_password.tt'
        );
        return;
    }

    # Validate new passwords match
    unless ($new_password eq $new_password_confirm) {
        $c->stash(
            error_msg => 'New passwords do not match.',
            template => 'user/change_password.tt'
        );
        return;
    }

    # Validate new password length
    unless (length($new_password) >= 8) {
        $c->stash(
            error_msg => 'New password must be at least 8 characters long.',
            template => 'user/change_password.tt'
        );
        return;
    }

    eval {
        my $hashed_password = $self->hash_password($new_password);
        $user->update({ password => $hashed_password });
    };

    if ($@) {
        # Log the error
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_change_password',
            "Error updating password: $@");

        $c->flash->{error_msg} = "An error occurred while changing your password. Please try again.";
        $c->response->redirect($c->uri_for('/user/change_password'));
        return;
    }

    my $chpw_ip = $c->req->address || 'unknown';
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_change_password',
        "AUDIT: Password changed user_id=" . ($c->session->{user_id} || 'unknown') . " username='" . $c->session->{username} . "' ip=$chpw_ip");

    eval {
        my $forgot_password_url = $c->uri_for('/user/forgot_password');
        $self->email_notification->send_password_changed_email($c, $user, $forgot_password_url);
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_change_password',
            "Password changed notification sent to: " . $user->email);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_change_password',
            "Failed to send password changed email: $@");
    }

    $c->flash->{success_msg} = "Your password has been changed successfully.";
    $c->response->redirect($c->uri_for('/user/profile'));
    return;
}

sub create_account :Local {
    my ($self, $c) = @_;

    # Redirect to register for backward compatibility
    $c->response->redirect($c->uri_for('/user/register'));
}
sub do_create_account :Local {
    my ($self, $c) = @_;

    my $submitted_token = $c->request->params->{csrf_token} // '';
    my $session_token   = $c->session->{csrf_token}         // '';
    my $honeypot        = $c->request->params->{website}    // '';
    my $reg_ip          = Comserv::Util::ClientIP->from_c($c);

    if ($honeypot ne '') {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_create_account',
            "Bot detected (honeypot filled) from ip=$reg_ip");
        $c->stash(error_msg => 'Registration failed. Please try again.', template => 'user/register.tt');
        return;
    }

    my $math_challenge_ans = $c->request->params->{math_challenge_ans} // '';
    my $expected_sum       = $c->session->{math_challenge_sum} // '';

    if ($expected_sum ne '' && $math_challenge_ans ne $expected_sum) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_create_account',
            "Bot detected (math challenge failed: submitted '$math_challenge_ans', expected '$expected_sum') from ip=$reg_ip");
            
        my $num1 = int(rand(8)) + 2;
        my $num2 = int(rand(8)) + 2;
        $c->session->{math_challenge_sum} = $num1 + $num2;
        
        my $csrf_token = sha256_hex(Crypt::URandom::urandom(32));
        $c->session->{csrf_token} = $csrf_token;
        
        $c->stash(
            csrf_token => $csrf_token,
            num1       => $num1,
            num2       => $num2,
            username   => $c->request->params->{username} // '',
            email      => $c->request->params->{email} // '',
            error_msg  => 'Security check failed. Please solve the arithmetic question correctly.',
            template   => 'user/register.tt'
        );
        return;
    }

    delete $c->session->{math_challenge_sum};

    if (!$submitted_token || !$session_token || $submitted_token ne $session_token) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_create_account',
            "CSRF token mismatch from ip=$reg_ip");
        $c->stash(error_msg => 'Your session has expired. Please try again.', template => 'user/register.tt');
        return;
    }

    delete $c->session->{csrf_token};

    my $username = $c->request->params->{username} // '';
    my $email    = $c->request->params->{email}    // '';

    $username =~ s/^\s+|\s+$//g;
    $email    =~ s/^\s+|\s+$//g;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_create_account',
        "Step 1 registration attempt for username: $username, email: $email");

    # Rate-limit registrations per IP (5 per hour; the block expires on its own)
    unless ($self->_login_throttle($c)->register_allowed($reg_ip)) {
        $c->res->status(429);
        $c->stash(error_msg => 'Too many registration attempts. Please wait an hour and try again.',
                  template  => 'user/register.tt');
        return;
    }

    unless ($username && $email) {
        $c->stash(error_msg => 'Username and email are required', template => 'user/register.tt');
        return;
    }

    unless ($username =~ /^[a-zA-Z0-9_]{3,50}$/) {
        $c->stash(error_msg => 'Username must be 3-50 characters and contain only letters, numbers, or underscores.', template => 'user/register.tt');
        return;
    }

    unless ($email =~ /^[a-zA-Z0-9._%+\-]+\@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}$/ && length($email) <= 255) {
        $c->stash(error_msg => 'Please enter a valid email address.', template => 'user/register.tt');
        return;
    }

    if ($self->_is_disposable_email($email)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_create_account',
            "Disposable email rejected: $email ip=" . ($c->req->address||'?'));
        $c->stash(error_msg => 'Temporary or disposable email addresses are not allowed. Please use a permanent email address.',
                  template  => 'user/register.tt');
        return;
    }

    my $existing_user = $c->model('DBEncy::User')->find({ username => $username });
    if ($existing_user) {
        $c->stash(
            error_msg => 'Username already exists. Please choose another.',
            template => 'user/register.tt'
        );
        return;
    }
    
    # Email must be globally unique — one account per person.
    # The same account can belong to multiple SiteNames via UserSiteRole.
    my $existing_email_user = $c->model('DBEncy::User')->find({ email => $email });
    if ($existing_email_user) {
        $c->stash(
            error_msg => 'An account with this email address already exists. Please log in, or ask your site administrator to grant you access to this site.',
            template => 'user/register.tt'
        );
        return;
    }
    
    my $new_user;
    my $verification_code;
    eval {
        $new_user = $c->model('DBEncy::User')->create({
            username => $username,
            email => $email,
            status => 'pending_verification',
            creation_context => 'self_registration',
            roles => 'guest',
        });
        
        $verification_code = $self->user_verification->generate_verification_code();
        $self->user_verification->create_verification_code($new_user, $verification_code);
        
        # Create UserSiteRole entry for the current site
        eval {
            my $reg_sitename = $c->stash->{SiteName} || 'CSC';
            my $site = $c->model('DBEncy')->resultset('Site')->search({ name => $reg_sitename })->single;
            
            if ($site) {
                my $role_to_grant = 'guest';
                if (lc($reg_sitename) ne 'csc') {
                    my $hosting = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search({
                        sitename => $reg_sitename,
                    }, { rows => 1 })->single;
                    if ($hosting && $hosting->contact_email && lc($hosting->contact_email) eq lc($email)) {
                        $role_to_grant = 'admin';
                    } else {
                        my $user_count = $c->model('DBEncy::UserSiteRole')->search({
                            site_id => $site->id,
                        })->count;
                        if ($user_count == 0) {
                            $role_to_grant = 'admin';
                        }
                    }
                }
                $c->model('DBEncy::UserSiteRole')->create({
                    user_id => $new_user->id,
                    site_id => $site->id,
                    role    => $role_to_grant,
                });
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_create_account',
                    "Created UserSiteRole for user " . $new_user->id . " on site $reg_sitename (site_id=" . $site->id . ") with role '$role_to_grant'");
            }
        };
        if ($@) {
            # Log the error but don't fail registration
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_create_account',
                "Could not create UserSiteRole (table may not exist): $@");
        }
        
        eval {
            my $ps = Comserv::Util::PointSystem->new(c => $c);
            $ps->apply_joining_bonus($new_user->id);
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_create_account',
                "Granted joining bonus to user_id=" . $new_user->id);
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_create_account',
                "Could not grant joining bonus: $@");
        }

        delete $c->session->{$_} for qw(
            username user_id roles first_name last_name email
            group_membership group_name SiteName theme_name debug_mode
        );
        $c->session->{verification_user_id} = $new_user->id;
        $c->session->{verification_code_display} = $verification_code;
        
        my $reg_ip = $c->req->address || 'unknown';
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_create_account',
            "AUDIT: Account created user_id=" . $new_user->id . " username='$username' email='$email' ip=$reg_ip context=self_registration");
    };
    
    if ($@) {
        my $error = $@;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_create_account',
            "Error creating user: $error");
        
        my $error_msg = "An error occurred during registration.";
        if ($error =~ /Duplicate entry.*username_unique/) {
            $error_msg = "This username is already taken. Please choose a different username.";
        }
        
        $c->stash(
            error_msg => $error_msg,
            template => 'user/register.tt'
        );
        
        # Send error notification to admin
        eval {
            $self->send_error_notification($c, "Registration Error", 
                "User attempted registration with username '$username', email '$email'. Error: $error");
        };
        
        return;
    }
    
    # Send verification email to user
    my $email_sent = 0;
    eval {
        $email_sent = $self->email_notification->send_verification_email($c, $new_user, $verification_code);
        if ($email_sent) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_create_account',
                "Verification email sent successfully to: " . $new_user->email);
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_create_account',
            "Failed to send verification email: $@");
    }
    $c->session->{email_sent} = $email_sent ? 1 : 0;
    
    # Send notification to admin about successful registration
    my $admin_notification_ok = 1;
    eval {
        my $admin_notified = $self->email_notification->send_admin_registration_notification($c, $new_user);
        if ($admin_notified) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_create_account',
                "Admin notification sent for new user: " . $new_user->username);
        } else {
            $admin_notification_ok = 0;
        }
    };
    if ($@) {
        $admin_notification_ok = 0;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_create_account',
            "Failed to send admin notification: $@");
    }
    
    # Provide user-visible feedback about admin notification
    if ($admin_notification_ok) {
        $c->flash->{success_msg} .= ' Admin notification sent to administrators.';
    } else {
        $c->flash->{error_msg} = 'Registration completed, but admin notification failed. Site administrators may not be aware of this new registration.';
    }
    
    $c->session->{admin_notification_status} = $admin_notification_ok ? 1 : 0;
    
    $c->response->redirect($c->uri_for('/user/verify_email'));
}

sub verify_email :Local {
    my ($self, $c) = @_;
    
    unless ($c->session->{verification_user_id}) {
        $c->response->redirect($c->uri_for('/user/register'));
        return;
    }
    
    if ($c->request->method eq 'POST') {
        my $code = $c->request->params->{code};
        my $user_id = $c->session->{verification_user_id};
        
        my $user = $c->model('DBEncy::User')->find($user_id);
        unless ($user) {
            $c->stash(
                error_msg => 'User not found. Please start registration again.',
                template => 'user/VerifyEmail.tt'
            );
            return;
        }
        
        # Real attempt limit for the e-mailed code (CA-20261205-10). The session
        # counter below only drives the admin alert; a dropped cookie resets it,
        # so the durable cap lives in LoginThrottle (system_log, no schema change).
        my $ip   = Comserv::Util::ClientIP->from_c($c);
        my $acct = 'uid:' . $user_id;
        my $thr  = eval { $self->_login_throttle($c) };
        my $gate = ($thr && ref $thr) ? eval { $thr->check_login($ip, $acct) } : undef;

        if ($thr && $gate && $gate->{action} eq 'block') {
            my $retry_s   = defined $gate->{retry_after} ? $gate->{retry_after} : 0;
            my $retry_min = int($retry_s / 60);
            $retry_min++ if $retry_s % 60;
            $retry_min = 1 if $retry_min < 1;

            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'verify_email',
                "verification blocked for user_id=$user_id ip=$ip reason="
                . ($gate->{reason} // '')
                . " retry=" . ($gate->{retry_after} // ''));

            $c->stash(
                error_msg  => 'Code entry is temporarily locked after too many wrong attempts. '
                            . "Please try again in about $retry_min "
                            . ($retry_min == 1 ? 'minute' : 'minutes')
                            . '.',
                code_failed => 1,
                template   => 'user/VerifyEmail.tt',
            );
            return;
        }

        my $verified = $self->user_verification->verify_code($user, $code);
        
        if ($verified) {
            my $verify_ip = $c->req->address || 'unknown';
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'verify_email',
                "AUDIT: Email verified user_id=$user_id ip=$verify_ip");
            
            # Send Step 2 completion notification to admin
            eval {
                $self->email_notification->send_admin_email_verified_notification($c, $user);
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'verify_email',
                    "Admin Step 2 notification sent for user: " . $user->username);
            };
            if ($@) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'verify_email',
                    "Failed to send admin Step 2 notification: $@");
            }

            delete $c->session->{verification_code_display};
            delete $c->session->{verify_fail_count};
            eval { $thr->record_success($ip, $acct) } if $thr;   # never break the page
            $c->response->redirect($c->uri_for('/user/complete_profile'));
        } else {
            my $fail_count = ($c->session->{verify_fail_count} || 0) + 1;
            $c->session->{verify_fail_count} = $fail_count;

            # Durable failure count for the throttle (session counter above is display/alert only).
            eval { $thr->record_failure($ip, $acct) } if $thr;

            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'verify_email',
                "Invalid or expired verification code for user_id=$user_id fail_count=$fail_count ip=" . ($c->req->address || 'unknown'));

            my $reason = ($code && length($code) == 6)
                ? 'Wrong or expired code entered'
                : 'Malformed code entered';

            if ($fail_count >= 2) {
                eval {
                    $self->email_notification->send_admin_verification_alert($c, $user, $reason);
                };
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'verify_email',
                    "Admin verification alert sent for user_id=$user_id") unless $@;
            }

            $c->stash(
                error_msg  => 'Invalid or expired verification code. You can request a new code below.',
                code_failed => 1,
                template   => 'user/VerifyEmail.tt',
            );
        }
    } else {
        $c->stash(template => 'user/VerifyEmail.tt');
    }
}

sub resend_verification_code :Local {
    my ($self, $c) = @_;

    unless ($c->session->{verification_user_id}) {
        $c->flash->{error_msg} = 'No active registration found. Please register again.';
        $c->response->redirect($c->uri_for('/user/register'));
        return;
    }

    my $user_id = $c->session->{verification_user_id};
    my $user    = $c->model('DBEncy::User')->find($user_id);

    unless ($user) {
        $c->flash->{error_msg} = 'User not found. Please register again.';
        $c->response->redirect($c->uri_for('/user/register'));
        return;
    }

    my $recent_count = eval {
        $user->verification_codes->search({
            created_at => { '>=' => DateTime->now->subtract(minutes => 2)->strftime('%Y-%m-%d %H:%M:%S') },
            verified_at => undef,
        })->count;
    } || 0;

    if ($recent_count > 0) {
        $c->flash->{error_msg} = 'A code was sent very recently. Please wait 2 minutes before requesting another.';
        $c->response->redirect($c->uri_for('/user/verify_email'));
        return;
    }

    my $new_code;
    eval {
        $new_code = $self->user_verification->generate_verification_code();
        $self->user_verification->create_verification_code($user, $new_code);
        $self->email_notification->send_verification_email($c, $user, $new_code);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'resend_verification_code',
            "Failed to resend code for user_id=$user_id: $@");
        $c->flash->{error_msg} = 'Failed to send a new code. Please try again or contact support.';
    } else {
        $c->session->{verification_code_display} = $new_code;
        $c->session->{email_sent}     = 1;
        $c->session->{verify_fail_count} = 0;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'resend_verification_code',
            "AUDIT: Verification code resent user_id=$user_id ip=" . ($c->req->address || 'unknown'));
        $c->flash->{success_msg} = 'A new verification code has been sent to your email address.';
    }

    $c->response->redirect($c->uri_for('/user/verify_email'));
}

sub resend_code_by_username :Local {
    my ($self, $c) = @_;

    return unless $self->_validate_csrf($c, 'resend_code_by_username', '/user/login');

    my $input = $c->req->param('username') // '';
    $input =~ s/^\s+|\s+$//g;

    unless ($input) {
        $c->flash->{error_msg} = 'Please enter your username or email address.';
        $c->res->redirect($c->uri_for('/user/login'));
        return;
    }

    my $user;
    eval {
        if ($input =~ /@/) {
            $user = $c->model('DBEncy::User')->find({ email => $input });
        } else {
            $user = $c->model('DBEncy::User')->find({ username => $input });
            $user ||= $c->model('DBEncy::User')->find({ email => $input });
        }
    };

    my $generic_ok = 'If that account exists and is awaiting verification, a new code has been sent.';

    unless ($user) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'resend_code_by_username',
            "Resend requested for unknown input='$input'");
        $c->flash->{success_msg} = $generic_ok;
        $c->res->redirect($c->uri_for('/user/login'));
        return;
    }

    my $user_status = $user->status || '';
    unless ($user_status eq 'pending_verification' || $user_status eq 'pending_setup') {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'resend_code_by_username',
            "Resend ignored for user_id=" . $user->id . " (status=$user_status)");
        $c->flash->{success_msg} = $generic_ok;
        $c->res->redirect($c->uri_for('/user/login'));
        return;
    }

    my $recent_count = eval {
        $user->verification_codes->search({
            created_at  => { '>=' => DateTime->now->subtract(minutes => 2)->strftime('%Y-%m-%d %H:%M:%S') },
            verified_at => undef,
        })->count;
    } || 0;

    if ($recent_count > 0) {
        $c->flash->{error_msg} = 'A code was sent very recently. Please wait 2 minutes before requesting another.';
        $c->res->redirect($c->uri_for('/user/login'));
        return;
    }

    eval {
        my $new_code = $self->user_verification->generate_verification_code();
        $self->user_verification->create_verification_code($user, $new_code);
        $self->email_notification->send_verification_email($c, $user, $new_code);
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'resend_code_by_username',
            "AUDIT: Verification code resent via login page user_id=" . $user->id
            . " ip=" . ($c->req->address || 'unknown'));
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'resend_code_by_username',
            "Failed to resend code for user_id=" . $user->id . ": $@");
        $c->flash->{error_msg} = 'Failed to send a new code. Please try again or contact support.';
        $c->res->redirect($c->uri_for('/user/login'));
        return;
    }

    $c->flash->{success_msg} = $generic_ok;
    $c->res->redirect($c->uri_for('/user/login'));
}

sub admin_send_password_reset :Local {
    my ($self, $c) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'admin_send_password_reset')) {
        $c->flash->{error_msg} = 'Access denied.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $user_id = $c->req->param('user_id');
    unless ($user_id && $user_id =~ /^\d+$/) {
        $c->flash->{error_msg} = 'Invalid or missing user ID.';
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $user = $c->model('DBEncy::User')->find($user_id);
    unless ($user) {
        $c->flash->{error_msg} = "User #$user_id not found.";
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    eval {
        my $token      = $self->user_verification->generate_reset_token();
        $self->user_verification->create_reset_token($user, $token);
        my $reset_link = $self->_public_reset_link($c, $token);
        $self->email_notification->send_password_reset_email($c, $user, $reset_link);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_send_password_reset',
            "Admin failed to send password reset for user_id=$user_id: $@");
        $c->flash->{error_msg} = 'Failed to send password reset email to ' . $user->email . ': ' . $@;
    } else {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_send_password_reset',
            "AUDIT: Admin " . ($c->session->{username} || '?') . " sent password reset"
            . " to user_id=$user_id email=" . $user->email
            . " admin_ip=" . ($c->req->address || 'unknown'));
        $c->flash->{success_msg} = 'Password reset email sent to ' . $user->email . '.';
    }

    # Same-site local path only (no open redirect); anything else falls back to the default page.
    my $return_to = $self->_safe_return_path($c, scalar $c->req->param('return_to')) || '/user/edit_user/' . $user_id;
    $c->response->redirect($c->uri_for($return_to));
}

sub admin_resend_verification :Local {
    my ($self, $c) = @_;

    my $roles = $c->session->{roles} || [];
    my @roles_list = ref $roles eq 'ARRAY' ? @$roles : split /,/, ($roles || '');
    unless (grep { lc($_) eq 'admin' || lc($_) eq 'site_admin' } @roles_list) {
        $c->flash->{error_msg} = 'Access denied.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $user_id = $c->req->param('user_id');
    unless ($user_id && $user_id =~ /^\d+$/) {
        $c->flash->{error_msg} = 'Invalid or missing user ID.';
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $user = $c->model('DBEncy::User')->find($user_id);
    unless ($user) {
        $c->flash->{error_msg} = "User #$user_id not found.";
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $new_code;
    eval {
        $new_code = $self->user_verification->generate_verification_code();
        $self->user_verification->create_verification_code($user, $new_code);
        $self->email_notification->send_verification_email($c, $user, $new_code);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_resend_verification',
            "Admin failed to resend code for user_id=$user_id: $@");
        $c->flash->{error_msg} = 'Failed to send verification code to ' . $user->email . ': ' . $@;
    } else {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_resend_verification',
            "AUDIT: Admin " . ($c->session->{username} || '?') . " resent verification code "
            . "to user_id=$user_id email=" . $user->email
            . " admin_ip=" . ($c->req->address || 'unknown'));
        $c->flash->{success_msg} = 'Verification code resent to ' . $user->email . '.';
    }

    # Same-site local path only (no open redirect); anything else falls back to the default page.
    my $return_to = $self->_safe_return_path($c, scalar $c->req->param('return_to')) || '/admin/users';
    $c->response->redirect($c->uri_for($return_to));
}

sub complete_profile :Local {
    my ($self, $c) = @_;
    
    unless ($c->session->{verification_user_id}) {
        $c->response->redirect($c->uri_for('/user/register'));
        return;
    }
    
    my $user_id = $c->session->{verification_user_id};
    my $user = $c->model('DBEncy::User')->find($user_id);
    
    unless ($user) {
        $c->response->redirect($c->uri_for('/user/register'));
        return;
    }
    
    if ($c->request->method eq 'POST') {
        my $first_name = $c->request->params->{first_name};
        my $last_name = $c->request->params->{last_name};
        my $password = $c->request->params->{password};
        my $password_confirm = $c->request->params->{password_confirm};
        
        unless ($first_name && $last_name && $password && $password_confirm) {
            $c->stash(
                error_msg => 'All fields are required',
                template => 'user/CompleteProfile.tt'
            );
            return;
        }
        
        unless ($password eq $password_confirm) {
            $c->stash(
                error_msg => 'Passwords do not match',
                template => 'user/CompleteProfile.tt'
            );
            return;
        }
        
        unless (length($password) >= 8) {
            $c->stash(
                error_msg => 'Password must be at least 8 characters long',
                template => 'user/CompleteProfile.tt'
            );
            return;
        }
        
        eval {
            my $hashed_password = $self->hash_password($password);
            my $roles_to_assign = 'normal';
            my $session_return_to = $c->session->{return_to};
            
            if ($session_return_to && $session_return_to =~ m{/workshop/add}) {
                $roles_to_assign = 'normal,workshop_leader';
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'complete_profile',
                    "Auto-assigning workshop_leader role due to return_to: $session_return_to");
            }

            my $now_str = DateTime->now->strftime('%Y-%m-%d %H:%M:%S');
            $user->update({
                first_name        => $first_name,
                last_name         => $last_name,
                password          => $hashed_password,
                status            => 'active',
                roles             => $roles_to_assign,
                email_verified_at => $now_str,
            });

            eval {
                $user->user_site_roles->search({ role => 'guest' })
                    ->update({ role => $roles_to_assign });
            };

            my $profile_ip = $c->req->address || 'unknown';
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'complete_profile',
                "AUDIT: Profile completed user_id=$user_id ip=$profile_ip status=active roles=$roles_to_assign");
        };
        
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'complete_profile',
                "Error completing profile: $@");
            $c->stash(
                error_msg => "An error occurred: $@",
                template => 'user/CompleteProfile.tt'
            );
            return;
        }
        
        delete $c->session->{verification_user_id};

        eval {
            $user->discard_changes;
            my $login_url = $c->uri_for('/user/login');
            $self->email_notification->send_welcome_email($c, $user, $login_url);
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'complete_profile',
                "Welcome email sent to: " . $user->email);
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'complete_profile',
                "Failed to send welcome email: $@");
        }

        eval {
            $self->email_notification->send_admin_profile_completion_notification($c, $user);
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'complete_profile',
                "Admin Step 3 notification sent for user: " . $user->username);
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'complete_profile',
                "Failed to send admin Step 3 notification: $@");
        }

        my $final_redirect = $self->_safe_return_path($c, $c->session->{return_to}) || $c->uri_for('/user/login');
        delete $c->session->{return_to};
        
        $c->flash->{success_msg} = "Registration complete! You can now log in.";
        $c->response->redirect($final_redirect);
    } else {
        $c->stash(template => 'user/CompleteProfile.tt');
    }
}

sub admin_create_user :Local {
    my ($self, $c) = @_;
    
    my $admin_auth = Comserv::Util::AdminAuth->new();
    
    unless ($admin_auth->check_admin_access($c, 'admin_create_user')) {
        $c->flash->{error_msg} = "Access denied. Admin access required.";
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_create_user',
        'Admin accessing user creation form');
    
    my $admin_type = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');
    my $sitename = $c->session->{SiteName};
    my $schema = $c->model('DBEncy');
    
    my @sites;
    if ($is_csc_admin) {
        @sites = $schema->resultset('Site')->search({}, { order_by => 'name' })->all;
    } else {
        my $site = $schema->resultset('Site')->search({ name => $sitename })->single;
        @sites = ($site) if $site;
    }

    my $available_roles = $self->_load_available_roles($c, $is_csc_admin, $sitename);

    if ($c->req->method eq 'POST') {
        my $first_name     = $c->req->params->{first_name};
        my $last_name      = $c->req->params->{last_name};
        my $email          = $c->req->params->{email};
        my $username       = $c->req->params->{username} || undef;
        my @selected_sites = $c->req->param('sitenames');
        my @selected_roles = $c->req->param('roles');

        unless ($first_name && $last_name && $email) {
            $c->stash(
                error_msg       => 'First name, last name, and email are required',
                sites           => \@sites,
                available_roles => $available_roles,
                template        => 'user/admin_create_user.tt',
            );
            return;
        }

        unless (@selected_sites && @selected_roles) {
            $c->stash(
                error_msg       => 'Please select at least one site and one role',
                sites           => \@sites,
                available_roles => $available_roles,
                template        => 'user/admin_create_user.tt',
            );
            return;
        }

        # One account per email address (globally unique).
        # If the email already exists, add that existing user to the selected sites
        # rather than creating a duplicate account.
        my $existing_user = $schema->resultset('User')->search({ email => $email })->single;

        if ($existing_user) {
            # Add the existing user to the selected sites/roles they don't already have
            my $added_sites  = 0;
            my $skipped_sites = 0;
            my $create_ip = $c->req->address || 'unknown';
            eval {
                foreach my $site_name (@selected_sites) {
                    my $site_obj = $schema->resultset('Site')->search({ name => $site_name })->single;
                    next unless $site_obj;
                    foreach my $role_name (@selected_roles) {
                        my $already = $schema->resultset('UserSiteRole')->search({
                            user_id => $existing_user->id,
                            site_id => $site_obj->id,
                            role    => $role_name,
                        })->count;
                        if ($already) {
                            $skipped_sites++;
                        } else {
                            $schema->resultset('UserSiteRole')->create({
                                user_id    => $existing_user->id,
                                site_id    => $site_obj->id,
                                role       => $role_name,
                                granted_by => $c->session->{user_id},
                            });
                            $added_sites++;
                        }
                    }
                }
            };

            if ($@) {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_create_user',
                    "Error adding existing user to sites: $@");
                $c->stash(
                    error_msg       => "An error occurred while adding user to sites: $@",
                    sites           => \@sites,
                    available_roles => $available_roles,
                    template        => 'user/admin_create_user.tt',
                );
                return;
            }

            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_create_user',
                "AUDIT: Existing user user_id=" . $existing_user->id . " email='$email' added to sites='" . join(',', @selected_sites) . "'"
                . " roles='" . join(',', @selected_roles) . "' added=$added_sites skipped=$skipped_sites"
                . " admin_id=" . ($c->session->{user_id} || 'unknown') . " ip=$create_ip");

            my $msg = "User '$email' already has an account.";
            if ($added_sites > 0) {
                $msg .= " They have been granted access to the selected site(s) with the chosen role(s).";
            } else {
                $msg .= " They already have the requested access to all selected site(s) — no changes made.";
            }
            $c->flash->{success_msg} = $msg;
            $c->response->redirect($c->uri_for('/admin/users'));
            return;
        }

        if ($username) {
            my $existing_username = $schema->resultset('User')->search({ username => $username })->count;
            if ($existing_username) {
                $c->stash(
                    error_msg       => 'A user with this username already exists',
                    sites           => \@sites,
                    available_roles => $available_roles,
                    template        => 'user/admin_create_user.tt',
                );
                return;
            }
        }

        eval {
            my $user = $schema->resultset('User')->create({
                username         => $username,
                first_name       => $first_name,
                last_name        => $last_name,
                email            => $email,
                status           => 'pending_setup',
                roles            => join(',', @selected_roles),
                created_by       => $c->session->{user_id},
                creation_context => 'admin_created',
                created_at       => DateTime->now->strftime('%Y-%m-%d %H:%M:%S'),
            });

            my $code = $self->user_verification->generate_verification_code();
            $self->user_verification->create_verification_code($user, $code);

            foreach my $site_name (@selected_sites) {
                my $site_obj = $schema->resultset('Site')->search({ name => $site_name })->single;
                next unless $site_obj;
                foreach my $role_name (@selected_roles) {
                    $schema->resultset('UserSiteRole')->create({
                        user_id    => $user->id,
                        site_id    => $site_obj->id,
                        role       => $role_name,
                        granted_by => $c->session->{user_id},
                    });
                }
            }

            my $create_ip = $c->req->address || 'unknown';
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_create_user',
                "AUDIT: Admin created user email='$email' new_user_id=" . $user->id
                . " roles=" . join(',', @selected_roles) . " sites=" . join(',', @selected_sites)
                . " admin_id=" . ($c->session->{user_id} || 'unknown') . " ip=$create_ip");

            my $login_url   = $c->uri_for('/user/login');
            my $admin_uname = $c->session->{username} || '';
            my $email_sent  = 0;
            eval {
                $email_sent = $self->email_notification->send_invitation_email(
                    $c, $user, $code, $login_url, $admin_uname
                );
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_create_user',
                    "Invitation email sent to: $email");
            };
            if ($@) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'admin_create_user',
                    "Failed to send invitation email to $email: $@");
            }

            my $success = "User created successfully.";
            $success .= $email_sent
                ? " An invitation email has been sent to $email."
                : " Invitation code: $code (email could not be sent - please share manually).";
            $c->flash->{success_msg} = $success;
            $c->response->redirect($c->uri_for('/admin/users'));
        };

        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_create_user',
                "Error creating user: $@");
            $c->stash(
                error_msg       => "An error occurred: $@",
                sites           => \@sites,
                available_roles => $available_roles,
                template        => 'user/admin_create_user.tt',
            );
            return;
        }
    } else {
        $c->stash(
            sites           => \@sites,
            available_roles => $available_roles,
            template        => 'user/admin_create_user.tt',
        );
    }
}

sub complete_username_setup :Local {
    my ($self, $c) = @_;
    
    my $email = $c->req->param('email') || $c->session->{setup_email};
    my $code = $c->req->param('code');
    
    unless ($email) {
        $c->flash->{error_msg} = 'Invalid setup link';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }
    
    my $user = $c->model('DBEncy::User')->find({ email => $email });
    
    unless ($user && $user->status eq 'pending_setup') {
        $c->flash->{error_msg} = 'Invalid or expired setup link';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }
    
    if ($c->req->method eq 'POST') {
        my $input_code = $c->req->params->{code};
        my $username = $c->req->params->{username};
        my $first_name = $c->req->params->{first_name};
        my $last_name = $c->req->params->{last_name};
        my $password = $c->req->params->{password};
        my $password_confirm = $c->req->params->{password_confirm};
        
        unless ($input_code && $username && $first_name && $last_name && $password && $password_confirm) {
            $c->stash(
                user => $user,
                error_msg => 'All fields are required',
                template => 'user/complete_username_setup.tt'
            );
            return;
        }
        
        my $verification = $self->user_verification->verify_code($user, $input_code);
        unless ($verification) {
            $c->stash(
                user => $user,
                error_msg => 'Invalid or expired verification code',
                template => 'user/complete_username_setup.tt'
            );
            return;
        }
        
        my $existing = $c->model('DBEncy::User')->find({ username => $username });
        if ($existing) {
            $c->stash(
                user => $user,
                error_msg => 'Username already taken',
                template => 'user/complete_username_setup.tt'
            );
            return;
        }
        
        unless ($password eq $password_confirm) {
            $c->stash(
                user => $user,
                error_msg => 'Passwords do not match',
                template => 'user/complete_username_setup.tt'
            );
            return;
        }
        
        unless (length($password) >= 8) {
            $c->stash(
                user => $user,
                error_msg => 'Password must be at least 8 characters long',
                template => 'user/complete_username_setup.tt'
            );
            return;
        }
        
        eval {
            $user->update({
                username => $username,
                first_name => $first_name,
                last_name => $last_name,
                password => $self->hash_password($password),
                status => 'active',
                email_verified_at => DateTime->now->strftime('%Y-%m-%d %H:%M:%S'),
            });
            
            my $setup_ip = $c->req->address || 'unknown';
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'complete_username_setup',
                "AUDIT: Account setup completed user_id=" . $user->id . " username='$username' email='$email' ip=$setup_ip status=active");
        };
        
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'complete_username_setup',
                "Error completing setup: $@");
            $c->stash(
                user => $user,
                error_msg => "An error occurred: $@",
                template => 'user/complete_username_setup.tt'
            );
            return;
        }
        
        delete $c->session->{setup_email};
        
        $c->flash->{success_msg} = "Account setup complete! You can now log in.";
        $c->response->redirect($c->uri_for('/user/login'));
    } else {
        $c->session->{setup_email} = $email;
        $c->stash(
            user => $user,
            template => 'user/complete_username_setup.tt'
        );
    }
}

sub complete_password_setup :Local {
    my ($self, $c) = @_;
    
    my $email = $c->req->param('email') || $c->session->{setup_email};
    
    unless ($email) {
        $c->flash->{error_msg} = 'Invalid setup link';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }
    
    my $user = $c->model('DBEncy::User')->find({ email => $email });
    
    unless ($user && $user->status eq 'pending_setup' && $user->username) {
        $c->flash->{error_msg} = 'Invalid or expired setup link';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }
    
    if ($c->req->method eq 'POST') {
        my $input_code = $c->req->params->{code};
        my $password = $c->req->params->{password};
        my $password_confirm = $c->req->params->{password_confirm};
        
        unless ($input_code && $password && $password_confirm) {
            $c->stash(
                user => $user,
                error_msg => 'All fields are required',
                template => 'user/complete_password_setup.tt'
            );
            return;
        }
        
        my $verification = $self->user_verification->verify_code($user, $input_code);
        unless ($verification) {
            $c->stash(
                user => $user,
                error_msg => 'Invalid or expired verification code',
                template => 'user/complete_password_setup.tt'
            );
            return;
        }
        
        unless ($password eq $password_confirm) {
            $c->stash(
                user => $user,
                error_msg => 'Passwords do not match',
                template => 'user/complete_password_setup.tt'
            );
            return;
        }
        
        unless (length($password) >= 8) {
            $c->stash(
                user => $user,
                error_msg => 'Password must be at least 8 characters long',
                template => 'user/complete_password_setup.tt'
            );
            return;
        }
        
        eval {
            $user->update({
                password => $self->hash_password($password),
                status => 'active',
                email_verified_at => DateTime->now->strftime('%Y-%m-%d %H:%M:%S'),
            });
            
            my $pw_setup_ip = $c->req->address || 'unknown';
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'complete_password_setup',
                "AUDIT: Password setup completed user_id=" . $user->id . " username='" . ($user->username || 'N/A') . "' email='$email' ip=$pw_setup_ip status=active");
        };
        
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'complete_password_setup',
                "Error completing password setup: $@");
            $c->stash(
                user => $user,
                error_msg => "An error occurred: $@",
                template => 'user/complete_password_setup.tt'
            );
            return;
        }
        
        delete $c->session->{setup_email};
        
        $c->flash->{success_msg} = "Account setup complete! You can now log in.";
        $c->response->redirect($c->uri_for('/user/login'));
    } else {
        $c->session->{setup_email} = $email;
        $c->stash(
            user => $user,
            template => 'user/complete_password_setup.tt'
        );
    }
}

sub list_users :Local :Args(0) {
    my ($self, $c) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'list_users')) {
        $c->res->redirect($c->uri_for('/user/login'));
        return;
    }

    my $q      = $c->req->param('q')      || '';
    my $field  = $c->req->param('by')     || 'email';
    my $sort   = $c->req->param('sort')   || '';
    my $schema = $c->model('DBEncy');
    my $now    = DateTime->now;
    my $month_ago = $now->clone->subtract(months => 1)->strftime('%Y-%m-%d %H:%M:%S');
    my $two_months_ago = $now->clone->subtract(months => 2)->strftime('%Y-%m-%d %H:%M:%S');

    my %where;
    if ($q) {
        my $like = { -like => '%' . $q . '%' };
        %where = $field eq 'username' ? (username => $like)
               : $field eq 'roles'    ? (roles    => $like)
               :                        (email    => $like);
    }

    my @all_users = $schema->resultset('User')->search(\%where,
        { order_by => { -asc => 'username' } })->all;

    my (@members, @verified, @pending);
    my $member_roles = qr/\b(admin|helpdesk|editor|member|moderator|workshop_leader)\b/i;

    for my $u (@all_users) {
        my $roles_str = $u->roles || '';
        my $status    = $u->status || '';
        my $ev_at     = $u->email_verified_at || '';
        my $ca_str    = $u->created_at || '';

        my $age_days = 0;
        eval {
            my $created = DateTime::Format::MySQL->parse_datetime($ca_str);
            $age_days = int($now->clone->subtract_datetime($created)->in_units('days'));
        };

        my $email_failed = 0;
        eval {
            my $code_count = $u->verification_codes->count;
            if ($code_count > 0 && !$ev_at && $status eq 'pending_verification') {
                my $active = $u->verification_codes->search({
                    expires_at  => { '>=' => DateTime->now->strftime('%Y-%m-%d %H:%M:%S') },
                    verified_at => undef,
                })->count;
                $email_failed = 1 if $active == 0;
            }
        };

        my $stale = ($age_days >= 30 && $status eq 'pending_verification') ? 1 : 0;

        my $created_date = '';
        $created_date = substr($ca_str, 0, 10) if $ca_str;

        my %row = (
            obj          => $u,
            id           => $u->id,
            username     => $u->username     || '',
            email        => $u->email        || '',
            first_name   => $u->first_name   || '',
            last_name    => $u->last_name    || '',
            roles        => $roles_str,
            status       => $status,
            created_at   => $ca_str,
            created_date => $created_date,
            email_verified_at => $ev_at,
            age_days     => $age_days,
            email_failed => $email_failed,
            stale        => $stale,
        );

        if ($roles_str =~ $member_roles) {
            push @members, \%row;
        } elsif ($ev_at || $status eq 'active') {
            push @verified, \%row;
        } else {
            push @pending, \%row;
        }
    }

    my $sort_by = $sort || '';
    for my $group (\@members, \@verified) {
        if ($sort_by eq 'date') {
            @$group = sort { $a->{created_at} cmp $b->{created_at} } @$group;
        } elsif ($sort_by eq 'email') {
            @$group = sort { $a->{email} cmp $b->{email} } @$group;
        } elsif ($sort_by eq 'role') {
            @$group = sort { $a->{roles} cmp $b->{roles} } @$group;
        } else {
            @$group = sort { $a->{username} cmp $b->{username} } @$group;
        }
    }
    if ($sort_by eq 'username') {
        @pending = sort { $a->{username} cmp $b->{username} } @pending;
    } elsif ($sort_by eq 'email') {
        @pending = sort { $a->{email} cmp $b->{email} } @pending;
    } else {
        @pending = sort { $b->{created_at} cmp $a->{created_at} } @pending;
    }

    $c->stash(
        members         => \@members,
        verified        => \@verified,
        pending         => \@pending,
        q               => $q,
        by              => $field,
        sort            => $sort_by,
        two_months_ago  => $two_months_ago,
        template        => 'user/list_users.tt',
    );
}

sub bulk_delete_users :Local :Args(0) {
    my ($self, $c) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'bulk_delete_users')) {
        $c->flash->{error_msg} = 'Access denied.';
        $c->res->redirect($c->uri_for('/user/list_users'));
        return;
    }

    return $c->res->redirect($c->uri_for('/user/list_users'))
        unless $c->req->method eq 'POST';

    my @ids = $c->req->param('delete_ids');
    unless (@ids) {
        $c->flash->{error_msg} = 'No users selected.';
        return $c->res->redirect($c->uri_for('/user/list_users'));
    }

    my $admin_uid = $c->session->{user_id};
    my $schema    = $c->model('DBEncy');
    my ($deleted, @errors) = (0);

    for my $uid (@ids) {
        next unless $uid =~ /^\d+$/;
        next if $uid == ($admin_uid // 0);

        my $user = eval { $schema->resultset('User')->find($uid) };
        next unless $user;

        eval {
            $schema->storage->dbh_do(sub {
                my ($storage, $dbh) = @_;
                for my $tbl (qw(
                    admin_presence
                    ai_support_sessions
                    api_tokens
                    benefactor_contributions
                    crypto_transactions
                    email_verification_codes
                    env_variable_audit_logs
                    event
                    internal_currency_accounts
                    job_applications
                    membership_service_access
                    password_reset_tokens
                    payment_transactions
                    plan_audit
                    point_accounts
                    user_api_keys
                    user_groups
                    user_memberships
                    user_site_roles
                    user_sites
                    workshop_roles
                )) {
                    eval { $dbh->do("DELETE FROM $tbl WHERE user_id = ?", undef, $uid) };
                }
                $dbh->do("DELETE FROM ai_support_sessions WHERE admin_user_id = ?", undef, $uid);
                $dbh->do("DELETE FROM ai_support_messages WHERE sender_user_id = ?", undef, $uid);
                $dbh->do("UPDATE internal_currency_transactions SET from_user_id = NULL WHERE from_user_id = ?", undef, $uid);
                $dbh->do("UPDATE internal_currency_transactions SET to_user_id = NULL WHERE to_user_id = ?", undef, $uid);
                $dbh->do("UPDATE jobs SET posted_by_user_id = NULL WHERE posted_by_user_id = ?", undef, $uid);
                $dbh->do("UPDATE point_ledger SET from_user_id = NULL WHERE from_user_id = ?", undef, $uid);
                $dbh->do("UPDATE point_ledger SET to_user_id = NULL WHERE to_user_id = ?", undef, $uid);
                my @conv_ids = map { $_->[0] }
                    @{ $dbh->selectall_arrayref("SELECT id FROM ai_conversations WHERE user_id = ?", undef, $uid) };
                if (@conv_ids) {
                    my $ph = join(',', ('?') x @conv_ids);
                    $dbh->do("DELETE FROM ai_messages WHERE conversation_id IN ($ph)", undef, @conv_ids);
                }
                $dbh->do("DELETE FROM ai_conversations WHERE user_id = ?", undef, $uid);
                for my $col_tbl (
                    ['content',                'created_by'],
                    ['content',                'updated_by'],
                    ['documentation',          'created_by'],
                    ['documentation',          'updated_by'],
                    ['env_variables',          'created_by'],
                    ['env_variables',          'updated_by'],
                    ['nfs_directory',          'created_by'],
                    ['system_cost_tracking',   'created_by'],
                    ['todo',                   'user_id'],
                    ['workshop_mail_templates','created_by'],
                    ['workshop_resource',      'uploaded_by'],
                ) {
                    my ($tbl, $col) = @$col_tbl;
                    eval { $dbh->do("UPDATE $tbl SET $col = NULL WHERE $col = ?", undef, $uid) };
                }
            });
        };

        my $del_err;
        eval {
            $schema->storage->dbh_do(sub {
                my ($storage, $dbh) = @_;
                $dbh->do("DELETE FROM users WHERE id = ?", undef, $uid);
            });
        };
        $del_err = "$@" if $@;
        if ($del_err) {
            push @errors, "id=$uid: $del_err";
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'bulk_delete_users',
                "Failed to delete user_id=$uid: $del_err");
        } else {
            $deleted++;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'bulk_delete_users',
                "AUDIT: Bulk-deleted user_id=$uid by admin_id=" . ($admin_uid || '?'));
        }
    }

    my $msg = "Deleted $deleted user(s).";
    $msg .= " " . scalar(@errors) . " error(s) — check log." if @errors;
    $c->flash->{success_msg} = $msg;
    $c->res->redirect($c->uri_for('/user/list_users'));
}
sub admin_purge_unverified :Local :Args(0) {
    my ($self, $c) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'admin_purge_unverified')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema    = $c->model('DBEncy');
    my $days_old  = int($c->req->param('days_old') // 7);
    $days_old     = 1 unless $days_old >= 1;

    my $cutoff_ts = DateTime->now->subtract(days => $days_old)->strftime('%Y-%m-%d %H:%M:%S');

    my @stale = $schema->resultset('User')->search(
        {
            status     => 'pending_verification',
            created_at => { '<' => $cutoff_ts },
        },
        { order_by => { -asc => 'created_at' } }
    )->all;

    if ($c->req->method eq 'POST' && $c->req->param('confirm')) {
        my $admin_uid = $c->session->{user_id};
        my $purged    = 0;
        my @errors;

        for my $user (@stale) {
            my $uid  = $user->id;
            my $uname = $user->username // $user->email // "id=$uid";
            next if $uid == ($admin_uid // 0);

            eval {
                $schema->storage->dbh_do(sub {
                    my ($storage, $dbh) = @_;
                    $dbh->do("DELETE FROM user_sites WHERE user_id = ?", undef, $uid);
                });
            };

            for my $rs_name (qw(
                WorkshopRole UserSiteRole UserGroup UserApiKeys ApiToken
                EmailVerificationCode PasswordResetToken
            )) {
                eval { $schema->resultset($rs_name)->search({ user_id => $uid })->delete };
            }

            eval { $schema->resultset('User')->search({ created_by => $uid })->update({ created_by => undef }) };

            my $del_err;
            eval { $user->delete };
            $del_err = "$@" if $@;

            if ($del_err) {
                push @errors, "user_id=$uid ($uname): $del_err";
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_purge_unverified',
                    "FAILED to purge user_id=$uid: $del_err");
            } else {
                $purged++;
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_purge_unverified',
                    "AUDIT: Purged pending user_id=$uid username=$uname by admin_id=$admin_uid");
            }
        }

        my $msg = "Purged $purged unverified account(s) older than $days_old day(s).";
        $msg   .= " Errors: " . scalar(@errors) . " — check server log." if @errors;
        $c->flash->{success_msg} = $msg;
        $c->response->redirect($c->uri_for('/user/admin_purge_unverified', { days_old => $days_old }));
        return;
    }

    my %buckets;
    for my $u (@stale) {
        my $age_days = 0;
        eval {
            my $created = DateTime::Format::MySQL->parse_datetime($u->created_at);
            $age_days = int(DateTime->now->subtract_datetime($created)->in_units('days'));
        };
        if    ($age_days < 7)  { $buckets{'1-6 days'}++ }
        elsif ($age_days < 30) { $buckets{'7-29 days'}++ }
        elsif ($age_days < 90) { $buckets{'30-89 days'}++ }
        else                   { $buckets{'90+ days'}++ }
    }

    $c->stash(
        stale_users => \@stale,
        days_old    => $days_old,
        total       => scalar(@stale),
        buckets     => \%buckets,
        template    => 'user/AdminPurgeUnverified.tt',
    );
    $c->forward($c->view('TT'));
}

sub do_admin_purge_single :Local :Args(1) {
    my ($self, $c, $user_id) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'do_admin_purge_single')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema    = $c->model('DBEncy');
    my $user      = $schema->resultset('User')->find($user_id);
    my $admin_uid = $c->session->{user_id};

    unless ($user) {
        $c->flash->{error_msg} = 'User not found.';
        $c->response->redirect($c->uri_for('/user/admin_purge_unverified'));
        return;
    }

    unless ($user->status eq 'pending_verification') {
        $c->flash->{error_msg} = 'This action only applies to pending_verification accounts.';
        $c->response->redirect($c->uri_for('/user/admin_purge_unverified'));
        return;
    }

    if ($user_id == ($admin_uid // 0)) {
        $c->flash->{error_msg} = 'Cannot delete your own account.';
        $c->response->redirect($c->uri_for('/user/admin_purge_unverified'));
        return;
    }

    my $uname = $user->username // $user->email // "id=$user_id";

    eval {
        $schema->storage->dbh_do(sub {
            my ($storage, $dbh) = @_;
            $dbh->do("DELETE FROM user_sites WHERE user_id = ?", undef, $user_id);
        });
    };

    for my $rs_name (qw(
        WorkshopRole UserSiteRole UserGroup UserApiKeys ApiToken
        EmailVerificationCode PasswordResetToken
    )) {
        eval { $schema->resultset($rs_name)->search({ user_id => $user_id })->delete };
    }

    eval { $schema->resultset('User')->search({ created_by => $user_id })->update({ created_by => undef }) };

    my $del_err;
    eval { $user->delete };
    $del_err = "$@" if $@;

    if ($del_err) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_admin_purge_single',
            "FAILED to purge user_id=$user_id: $del_err");
        $c->flash->{error_msg} = "Failed to delete $uname: $del_err";
    } else {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_admin_purge_single',
            "AUDIT: Purged pending user_id=$user_id username=$uname by admin_id=$admin_uid");
        $c->flash->{success_msg} = "Deleted unverified account: $uname";
    }

    $c->response->redirect($c->uri_for('/user/admin_purge_unverified'));
}

sub edit_user :Local :Args(1) {
    my ($self, $c) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'edit_user')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $user_id = $c->request->arguments->[0];
    my $schema  = $c->model('DBEncy');
    my $user    = $schema->resultset('User')->find($user_id);

    unless ($user) {
        $c->flash->{error_msg} = 'User not found.';
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $admin_type   = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');
    my $sitename     = $c->session->{SiteName};

    unless ($is_csc_admin) {
        my $site_obj = $schema->resultset('Site')->search({ name => $sitename })->single;
        if ($site_obj) {
            my $access = $schema->resultset('UserSiteRole')->search({
                user_id => $user_id,
                site_id => $site_obj->id,
            })->count;
            unless ($access) {
                $c->flash->{error_msg} = 'Access denied. You can only edit users in your site.';
                $c->response->redirect($c->uri_for('/admin/users'));
                return;
            }
        }
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_user',
        "Admin editing user_id=$user_id");

    my $available_roles = $self->_load_available_roles($c, $is_csc_admin, $sitename);

    my @all_sites;
    my %user_site_ids;
    eval {
        @all_sites = $is_csc_admin
            ? $schema->resultset('Site')->search({}, { order_by => 'name' })->all
            : $schema->resultset('Site')->search({ name => $sitename }, { order_by => 'name' })->all;

        my @usr = $schema->resultset('UserSiteRole')->search(
            { user_id => $user_id },
            { columns => ['site_id'], distinct => 1 }
        )->all;
        for my $sr (@usr) {
            $user_site_ids{$sr->site_id} = 1 if defined $sr->site_id;
        }
    };

    $c->stash(
        user            => $user,
        available_roles => $available_roles,
        is_csc_admin    => $is_csc_admin,
        all_sites       => \@all_sites,
        user_site_ids   => \%user_site_ids,
        template        => 'user/edit_user.tt',
    );
}

sub do_edit_user :Local :Args(1) {
    my ($self, $c) = @_;
    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'do_edit_user')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $user_id  = $c->request->arguments->[0];
    my $schema   = $c->model('DBEncy');
    my $user     = $schema->resultset('User')->find($user_id);

    unless ($user) {
        $c->flash->{error_msg} = 'User not found.';
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $admin_type   = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');
    my $sitename     = $c->session->{SiteName};

    unless ($is_csc_admin) {
        my $site_obj = $schema->resultset('Site')->search({ name => $sitename })->single;
        if ($site_obj) {
            my $access = $schema->resultset('UserSiteRole')->search({
                user_id => $user_id,
                site_id => $site_obj->id,
            })->count;
            unless ($access) {
                $c->flash->{error_msg} = 'Access denied. You can only edit users in your site.';
                $c->response->redirect($c->uri_for('/admin/users'));
                return;
            }
        }
    }

    my $available_roles = $self->_load_available_roles($c, $is_csc_admin, $sitename);

    my @all_sites;
    my %user_site_ids;
    eval {
        @all_sites = $is_csc_admin
            ? $schema->resultset('Site')->search({}, { order_by => 'name' })->all
            : $schema->resultset('Site')->search({ name => $sitename }, { order_by => 'name' })->all;

        my @usr = $schema->resultset('UserSiteRole')->search(
            { user_id => $user_id },
            { columns => ['site_id'], distinct => 1 }
        )->all;
        for my $sr (@usr) {
            $user_site_ids{$sr->site_id} = 1 if defined $sr->site_id;
        }
    };

    my $username   = $c->req->params->{username} || undef;
    my $first_name = $c->req->params->{first_name};
    my $last_name  = $c->req->params->{last_name};
    my $email      = $c->req->params->{email};
    my @roles_arr  = $c->req->param('roles');
    my $roles_str  = join(',', @roles_arr);
    my $status     = $c->req->params->{status};
    my @new_site_names = $c->req->param('sitenames');

    unless ($email) {
        $c->stash(
            user            => $user,
            available_roles => $available_roles,
            is_csc_admin    => $is_csc_admin,
            all_sites       => \@all_sites,
            user_site_ids   => \%user_site_ids,
            error_msg       => 'Email is required.',
            template        => 'user/edit_user.tt',
        );
        return;
    }

    if ($username && $username ne ($user->username || '')) {
        my $existing = $schema->resultset('User')->search({
            username => $username,
            id       => { '!=' => $user_id },
        })->count;
        if ($existing) {
            $c->stash(
                user            => $user,
                available_roles => $available_roles,
                is_csc_admin    => $is_csc_admin,
                all_sites       => \@all_sites,
                user_site_ids   => \%user_site_ids,
                error_msg       => "Username '$username' is already taken.",
                template        => 'user/edit_user.tt',
            );
            return;
        }
    }

    if ($email ne ($user->email // '')) {
        my $existing = $schema->resultset('User')->search({
            email => $email,
            id    => { '!=' => $user_id },
        })->count;
        if ($existing) {
            $c->stash(
                user            => $user,
                available_roles => $available_roles,
                is_csc_admin    => $is_csc_admin,
                all_sites       => \@all_sites,
                user_site_ids   => \%user_site_ids,
                error_msg       => "Email '$email' is already in use.",
                template        => 'user/edit_user.tt',
            );
            return;
        }
    }

    eval {
        $user->update({
            username   => $username,
            first_name => $first_name,
            last_name  => $last_name,
            email      => $email,
            roles      => $roles_str,
            status     => $status,
        });

        my %allowed_site_ids;
        for my $s (@all_sites) {
            $allowed_site_ids{$s->id} = $s->name;
        }

        my %new_site_ids_wanted;
        for my $sn (@new_site_names) {
            my $s = $schema->resultset('Site')->search({ name => $sn })->single;
            if ($s && exists $allowed_site_ids{$s->id}) {
                $new_site_ids_wanted{$s->id} = 1;
            }
        }

        my @current_sr = $schema->resultset('UserSiteRole')->search(
            { user_id => $user_id, site_id => { -in => [keys %allowed_site_ids] } }
        )->all;
        my %current_site_ids;
        for my $sr (@current_sr) {
            $current_site_ids{$sr->site_id} = 1 if defined $sr->site_id;
        }

        for my $sid (keys %current_site_ids) {
            unless (exists $new_site_ids_wanted{$sid}) {
                $schema->resultset('UserSiteRole')->search({
                    user_id => $user_id,
                    site_id => $sid,
                })->delete;
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_edit_user',
                    "Removed site_id=$sid from user_id=$user_id");
            }
        }

        my $admin_uid  = $c->session->{user_id};
        for my $sid (keys %new_site_ids_wanted) {
            unless (exists $current_site_ids{$sid}) {
                for my $role (@roles_arr ? @roles_arr : ('normal')) {
                    eval {
                        $schema->resultset('UserSiteRole')->create({
                            user_id    => $user_id,
                            site_id    => $sid,
                            role       => $role,
                            granted_by => $admin_uid,
                        });
                    };
                }
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_edit_user',
                    "Added site_id=$sid to user_id=$user_id with roles=$roles_str");
            }
        }
    };

    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_edit_user',
            "Error updating user_id=$user_id: $@");
        $c->stash(
            user            => $user,
            available_roles => $available_roles,
            is_csc_admin    => $is_csc_admin,
            all_sites       => \@all_sites,
            user_site_ids   => \%user_site_ids,
            error_msg       => "An error occurred while saving changes: $@",
            template        => 'user/edit_user.tt',
        );
        return;
    }

    my $edit_ip = $c->req->address || 'unknown';
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_edit_user',
        "AUDIT: Admin edited user user_id=$user_id email='$email' roles='$roles_str' status='$status' sites='" . join(',', @new_site_names) . "' admin_id=" . ($c->session->{user_id} || 'unknown') . " ip=$edit_ip");

    $c->flash->{success_msg} = 'User updated successfully.';
    $c->response->redirect($c->uri_for('/admin/users'));
}

sub admin_suspend_user :Local :Args(1) {
    my ($self, $c, $user_id) = @_;
    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'admin_suspend_user')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema = $c->model('DBEncy');
    my $user   = $schema->resultset('User')->find($user_id);

    unless ($user) {
        $c->flash->{error_msg} = 'User not found.';
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $admin_type   = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');
    my $sitename     = $c->session->{SiteName};

    unless ($is_csc_admin) {
        my $site_obj = $schema->resultset('Site')->search({ name => $sitename })->single;
        if ($site_obj) {
            my $access = $schema->resultset('UserSiteRole')->search({
                user_id => $user_id,
                site_id => $site_obj->id,
            })->count;
            unless ($access) {
                $c->flash->{error_msg} = 'Access denied. You can only manage users in your site.';
                $c->response->redirect($c->uri_for('/admin/users'));
                return;
            }
        }
    }

    my $admin_uid = $c->session->{user_id};

    eval {
        $user->update({ status => 'suspended' });
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_suspend_user',
            "Error suspending user_id=$user_id: $@");
        $c->flash->{error_msg} = 'An error occurred while suspending the account.';
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $susp_action_ip = $c->req->address || 'unknown';
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_suspend_user',
        "AUDIT: Account suspended user_id=$user_id admin_id=$admin_uid sitename='$sitename' ip=$susp_action_ip");

    eval {
        $self->email_notification->send_account_suspended_email($c, $user);
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_suspend_user',
            "Account suspended notification sent to: " . $user->email);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'admin_suspend_user',
            "Failed to send account suspended email: $@");
    }

    $c->flash->{success_msg} = 'User account suspended successfully.';
    $c->response->redirect($c->uri_for('/admin/users'));
}

sub admin_activate_user :Local :Args(1) {
    my ($self, $c, $user_id) = @_;
    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'admin_activate_user')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema = $c->model('DBEncy');
    my $user   = $schema->resultset('User')->find($user_id);

    unless ($user) {
        $c->flash->{error_msg} = 'User not found.';
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $admin_type   = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');
    my $sitename     = $c->session->{SiteName};

    unless ($is_csc_admin) {
        my $site_obj = $schema->resultset('Site')->search({ name => $sitename })->single;
        if ($site_obj) {
            my $access = $schema->resultset('UserSiteRole')->search({
                user_id => $user_id,
                site_id => $site_obj->id,
            })->count;
            unless ($access) {
                $c->flash->{error_msg} = 'Access denied. You can only manage users in your site.';
                $c->response->redirect($c->uri_for('/admin/users'));
                return;
            }
        }
    }

    my $admin_uid = $c->session->{user_id};

    eval {
        $user->update({ status => 'active' });
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_activate_user',
            "Error activating user_id=$user_id: $@");
        $c->flash->{error_msg} = 'An error occurred while activating the account.';
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $act_ip = $c->req->address || 'unknown';
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_activate_user',
        "AUDIT: Account activated user_id=$user_id admin_id=$admin_uid sitename='$sitename' ip=$act_ip");

    $c->flash->{success_msg} = 'User account activated successfully.';
    $c->response->redirect($c->uri_for('/admin/users'));
}

sub admin_delete_user :Local :Args(1) {
    my ($self, $c, $user_id) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'admin_delete_user')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema = $c->model('DBEncy');
    my $user   = $schema->resultset('User')->find($user_id);

    unless ($user) {
        $c->flash->{error_msg} = 'User not found.';
        $c->response->redirect($c->uri_for('/user/list_users'));
        return;
    }

    my $admin_type   = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');
    my $sitename     = $c->session->{SiteName};
    my $admin_uid    = $c->session->{user_id};

    if ($user_id == $admin_uid) {
        $c->flash->{error_msg} = 'You cannot delete your own account.';
        $c->response->redirect($c->uri_for('/user/list_users'));
        return;
    }

    unless ($is_csc_admin) {
        my $site_obj = $schema->resultset('Site')->search({ name => $sitename })->single;
        if ($site_obj) {
            my $access = $schema->resultset('UserSiteRole')->search({
                user_id => $user_id,
                site_id => $site_obj->id,
            })->count;
            unless ($access) {
                $c->flash->{error_msg} = 'Access denied. You can only delete users in your site.';
                $c->response->redirect($c->uri_for('/user/list_users'));
                return;
            }
        }
    }

    my (@todos, @ai_convos, @assignable_users);
    if ($is_csc_admin) {
        eval { @todos = $schema->resultset('Todo')->search({ user_id => $user_id })->all };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'admin_delete_user',
                "Could not load todos for user_id=$user_id: $@");
        }
        eval { @ai_convos = $schema->resultset('AiConversation')->search({ user_id => $user_id })->all };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'admin_delete_user',
                "Could not load ai_convos for user_id=$user_id: $@");
        }
        eval {
            @assignable_users = $schema->resultset('User')->search(
                { id => { '!=' => $user_id }, status => 'active' },
                { columns => [qw(id username first_name last_name email)], order_by => 'username' }
            )->all;
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'admin_delete_user',
                "Could not load assignable_users: $@");
        }
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_delete_user',
        "Displaying delete confirmation for user_id=$user_id");

    $c->stash(
        user             => $user,
        todos            => \@todos,
        ai_convos        => \@ai_convos,
        assignable_users => \@assignable_users,
        is_csc_admin     => $is_csc_admin,
        template         => 'user/AdminDeleteUser.tt',
    );
    $c->forward($c->view('TT'));
}

sub do_admin_delete_user :Local :Args(1) {
    my ($self, $c, $user_id) = @_;
    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'do_admin_delete_user')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema    = $c->model('DBEncy');
    my $user      = $schema->resultset('User')->find($user_id);
    my $admin_uid = $c->session->{user_id};

    unless ($user) {
        $c->flash->{error_msg} = 'User not found.';
        $c->response->redirect($c->uri_for('/user/list_users'));
        return;
    }

    if ($user_id == $admin_uid) {
        $c->flash->{error_msg} = 'You cannot delete your own account.';
        $c->response->redirect($c->uri_for('/user/list_users'));
        return;
    }

    my $admin_type   = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');

    my $deleted_username = $user->username // $user->email // "id=$user_id";

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_admin_delete_user',
        "Starting deletion of user_id=$user_id username=$deleted_username by admin_id=$admin_uid");

    # Step 1: Handle optional related records BEFORE entering transaction
    # (avoids MySQL transaction abort from missing tables inside txn_do)

    if ($is_csc_admin) {
        my $todo_action     = $c->req->params->{todo_action}   || 'delete';
        my $todo_assignee   = $c->req->params->{todo_assignee} || $admin_uid;
        my $aiconv_action   = $c->req->params->{aiconv_action}   || 'delete';
        my $aiconv_assignee = $c->req->params->{aiconv_assignee} || $admin_uid;

        eval {
            if ($todo_action eq 'reassign') {
                $schema->resultset('Todo')->search({ user_id => $user_id })
                    ->update({ user_id => $todo_assignee });
            } elsif ($todo_action eq 'flag') {
                $schema->resultset('Todo')->search({ user_id => $user_id })
                    ->update({ user_id => $admin_uid });
            } else {
                $schema->resultset('Todo')->search({ user_id => $user_id })->delete;
            }
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_admin_delete_user',
            "Todo handling result: " . ($@ ? "error: $@" : "ok")) if $@;

        eval {
            my @conv_ids = map { $_->id }
                $schema->resultset('AiConversation')->search({ user_id => $user_id })->all;
            if (@conv_ids) {
                $schema->resultset('AiMessage')->search({ conversation_id => { -in => \@conv_ids } })->delete;
            }
            if ($aiconv_action eq 'reassign') {
                $schema->resultset('AiConversation')->search({ user_id => $user_id })
                    ->update({ user_id => $aiconv_assignee });
            } elsif ($aiconv_action eq 'flag') {
                $schema->resultset('AiConversation')->search({ user_id => $user_id })
                    ->update({ user_id => $admin_uid });
            } else {
                $schema->resultset('AiConversation')->search({ user_id => $user_id })->delete;
            }
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_admin_delete_user',
            "AI conversation handling result: error: $@") if $@;
    } else {
        eval { $schema->resultset('Todo')->search({ user_id => $user_id })->delete };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_admin_delete_user',
            "Todo delete error: $@") if $@;

        eval {
            my @conv_ids = map { $_->id }
                $schema->resultset('AiConversation')->search({ user_id => $user_id })->all;
            if (@conv_ids) {
                $schema->resultset('AiMessage')->search({ conversation_id => { -in => \@conv_ids } })->delete;
            }
            $schema->resultset('AiConversation')->search({ user_id => $user_id })->delete;
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_admin_delete_user',
            "AiConversation delete error: $@") if $@;
    }

    # Step 2: Clean up optional FK tables — log each failure but continue

    # user_sites table: schema mismatch (no 'id' column in actual table) — use raw SQL
    eval {
        $schema->storage->dbh_do(sub {
            my ($storage, $dbh) = @_;
            $dbh->do("DELETE FROM user_sites WHERE user_id = ?", undef, $user_id);
        });
    };
    if ($@) {
        my $err = "$@";
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_admin_delete_user',
            "Raw SQL cleanup of user_sites for user_id=$user_id: $err");
    }

    for my $rs_name (qw(
        WorkshopRole UserSiteRole UserGroup UserApiKeys ApiToken
        EmailVerificationCode PasswordResetToken PlanAudit
        EnvVariableAuditLog WebSearchResult Participant
    )) {
        eval { $schema->resultset($rs_name)->search({ user_id => $user_id })->delete };
        if ($@) {
            my $err = "$@";
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'do_admin_delete_user',
                "Cleanup of $rs_name for user_id=$user_id: $err");
        }
    }

    # Step 3: NULL out FK columns that cannot be deleted (financial/audit trails)
    eval {
        $schema->storage->dbh_do(sub {
            my ($storage, $dbh) = @_;
            for my $stmt (
                "UPDATE point_ledger SET from_user_id = NULL WHERE from_user_id = $user_id",
                "UPDATE point_ledger SET to_user_id   = NULL WHERE to_user_id   = $user_id",
                "UPDATE internal_currency_transactions SET from_user_id = NULL WHERE from_user_id = $user_id",
                "UPDATE internal_currency_transactions SET to_user_id   = NULL WHERE to_user_id   = $user_id",
                "UPDATE jobs SET posted_by_user_id = NULL WHERE posted_by_user_id = $user_id",
                "UPDATE content SET created_by = NULL WHERE created_by = $user_id",
                "UPDATE content SET updated_by = NULL WHERE updated_by = $user_id",
                "UPDATE documentation SET created_by = NULL WHERE created_by = $user_id",
                "UPDATE documentation SET updated_by = NULL WHERE updated_by = $user_id",
                "UPDATE env_variables SET created_by = NULL WHERE created_by = $user_id",
                "UPDATE env_variables SET updated_by = NULL WHERE updated_by = $user_id",
                "UPDATE nfs_directory SET created_by = NULL WHERE created_by = $user_id",
                "UPDATE system_cost_tracking SET created_by = NULL WHERE created_by = $user_id",
                "UPDATE workshop_mail_templates SET created_by = NULL WHERE created_by = $user_id",
                "UPDATE workshop_resource SET uploaded_by = NULL WHERE uploaded_by = $user_id",
                "DELETE FROM benefactor_contributions WHERE user_id = $user_id",
                "DELETE FROM crypto_transactions WHERE user_id = $user_id",
                "DELETE FROM payment_transactions WHERE user_id = $user_id",
                "DELETE FROM job_applications WHERE user_id = $user_id",
                "DELETE FROM membership_service_access WHERE user_id = $user_id",
                "DELETE FROM admin_presence WHERE user_id = $user_id",
                "DELETE FROM ai_support_messages WHERE sender_user_id = $user_id",
                "DELETE FROM ai_support_sessions WHERE admin_user_id = $user_id",
            ) {
                eval { $dbh->do($stmt) };
            }
        });
    };
    eval {
        $schema->resultset('User')->search({ created_by => $user_id })
            ->update({ created_by => undef });
    };

    # Step 4: Delete the user record via raw SQL to bypass DBIC cascade logic
    # (DBIC cascade would SELECT related tables whose schema may not match the live DB)
    my $delete_err;
    eval {
        $schema->storage->dbh_do(sub {
            my ($storage, $dbh) = @_;
            $dbh->do("DELETE FROM users WHERE id = ?", undef, $user_id);
        });
    };
    $delete_err = "$@" if $@;

    if ($delete_err) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'do_admin_delete_user',
            "FAILED to delete user_id=$user_id username=$deleted_username: $delete_err");
        $self->send_error_notification($c,
            "User deletion failed: $deleted_username",
            "user_id=$user_id\nerror=$delete_err");
        $c->flash->{error_msg} = "Failed to delete user '$deleted_username': $delete_err";
        $c->response->redirect($c->uri_for('/user/list_users'));
        return;
    }

    my $del_ip = $c->req->address || 'unknown';
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_admin_delete_user',
        "AUDIT: User deleted username='$deleted_username' user_id=$user_id admin_id=$admin_uid ip=$del_ip");

    $c->flash->{success_msg} = "User '$deleted_username' deleted successfully.";
    $c->response->redirect($c->uri_for('/user/list_users'));
}

sub register :Local {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'register',
        'Displaying registration form (Step 1)');
    
    my $return_to = $self->_safe_return_path($c, scalar $c->req->param('return_to'));
    if ($return_to) {
        $c->session->{return_to} = $return_to;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'register',
            "Stored return_to in session: $return_to");
    }

    my $csrf_token = sha256_hex(Crypt::URandom::urandom(32));
    $c->session->{csrf_token} = $csrf_token;

    my $num1 = int(rand(8)) + 2; # 2 to 9
    my $num2 = int(rand(8)) + 2; # 2 to 9
    $c->session->{math_challenge_sum} = $num1 + $num2;

    $c->stash(
        csrf_token => $csrf_token,
        num1       => $num1,
        num2       => $num2,
        template   => 'user/register.tt'
    );
}
sub welcome :Local {
    my ($self, $c) = @_;

    # Display the welcome page
    $c->stash(template => 'user/welcome.tt');
    $c->forward($c->view('TT'));
}
sub forgot_password :Local {
    my ($self, $c) = @_;

    # Log access to the forgot password page
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'forgot_password', 'Accessing forgot password page');

    # Pre-fill from query param (set by the login form's JS forgot-password link)
    my $prefill = $c->req->param('email') || '';

    if ($c->req->method eq 'POST') {
        my $input = $c->req->params->{email} || '';
        $input =~ s/^\s+|\s+$//g;

        if (!$input) {
            $c->stash(
                error_msg    => 'Please enter your username or email address.',
                prefill_email => $input,
                template     => 'user/forgot_password.tt',
            );
            $c->forward($c->view('TT'));
            return;
        }

        # Find user by email or username
        my $user;
        eval {
            if ($input =~ /@/) {
                $user = $c->model('DBEncy::User')->find({ email => $input });
            } else {
                $user = $c->model('DBEncy::User')->find({ username => $input });
                # If not found by username, try email anyway
                $user ||= $c->model('DBEncy::User')->find({ email => $input });
            }
        };
        my $lookup_err = "$@" if $@;
        if ($lookup_err) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'forgot_password',
                "DB error looking up user '$input': $lookup_err");
        }

        if ($user) {
            my $reset_err;
            eval {
                my $token = $self->user_verification->generate_reset_token();
                $self->user_verification->create_reset_token($user, $token);

                my $reset_link = $self->_public_reset_link($c, $token);
                my $req_ip = $c->req->address || 'unknown';

                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'forgot_password',
                    "AUDIT: Password reset requested user_id=" . $user->id . " input='$input' ip=$req_ip");

                $c->session->{reset_token} = $token;
                $c->session->{reset_email} = $user->email;

                eval {
                    $self->email_notification->send_password_reset_email($c, $user, $reset_link);
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'forgot_password',
                        "Password reset email sent to: " . ($user->email||''));
                };
                if ($@) {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'forgot_password',
                        "Failed to send password reset email: $@");
                }
            };
            $reset_err = "$@" if $@;
            if ($reset_err) {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'forgot_password',
                    "Error generating reset token for '$input': $reset_err");
            }
        } else {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'forgot_password',
                "Password reset requested for unknown input: '$input'");
        }

        # Always show generic success message (security — don't reveal whether user exists)
        $c->stash(success_msg => 'If an account exists with that username or email, reset instructions have been sent.');
        $c->stash(template => 'user/forgot_password.tt');
        $c->forward($c->view('TT'));
        return;
    }

    # GET — display form, pre-filled if query param provided
    $c->stash(
        prefill_email => $prefill,
        template      => 'user/forgot_password.tt',
    );
    $c->forward($c->view('TT'));
}

sub reset_password :Local {
    my ($self, $c) = @_;

    my $token     = $c->req->param('token');
    my $home_path = '/' . lc($c->stash->{SiteName} || $c->session->{SiteName} || '');
    $home_path = '/' if $home_path eq '/';

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'reset_password',
        "Accessing reset password page with token: " . ($token ? 'present' : 'missing'));

    # ── GET ──────────────────────────────────────────────────────────────────
    if ($c->req->method ne 'POST') {
        # If the user is already logged in and the token is invalid/used,
        # redirect home instead of showing a confusing error.
        if ($c->session->{username}) {
            my $record = $token
                ? $self->user_verification->verify_reset_token($c->model('DBEncy'), $token)
                : undef;
            unless ($record) {
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'reset_password',
                    "Already logged in; token invalid/used — redirecting home");
                $c->res->redirect($c->uri_for($home_path));
                return;
            }
        } elsif (!$token) {
            $c->flash->{error_msg} = 'No reset link provided. Please use the link from your email.';
            $c->res->redirect($c->uri_for('/user/forgot_password'));
            return;
        } else {
            my $record = $self->user_verification->verify_reset_token($c->model('DBEncy'), $token);
            unless ($record) {
                $c->stash(
                    error_msg => 'This reset link has already been used or has expired. Please request a new one.',
                    template  => 'user/reset_password.tt',
                );
                $c->forward($c->view('TT'));
                return;
            }
        }

        $c->stash(template => 'user/reset_password.tt', token => $token);
        $c->forward($c->view('TT'));
        return;
    }

    # ── POST ─────────────────────────────────────────────────────────────────
    my $new_password    = $c->req->param('new_password')    || '';
    my $password_confirm = $c->req->param('password_confirm') || '';

    unless ($token) {
        $c->stash(error_msg => 'Missing reset token.', template => 'user/reset_password.tt');
        $c->forward($c->view('TT'));
        return;
    }
    unless ($new_password && $password_confirm) {
        $c->stash(error_msg => 'Please enter and confirm your new password.',
            template => 'user/reset_password.tt', token => $token);
        $c->forward($c->view('TT'));
        return;
    }
    if ($new_password ne $password_confirm) {
        $c->stash(error_msg => 'Passwords do not match.',
            template => 'user/reset_password.tt', token => $token);
        $c->forward($c->view('TT'));
        return;
    }
    if (length($new_password) < 8) {
        $c->stash(error_msg => 'Password must be at least 8 characters.',
            template => 'user/reset_password.tt', token => $token);
        $c->forward($c->view('TT'));
        return;
    }

    my $reset_record = $self->user_verification->verify_reset_token($c->model('DBEncy'), $token);
    unless ($reset_record) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'reset_password',
            "POST: invalid/expired/used reset token");
        $c->stash(error_msg => 'This reset link has already been used or has expired. Please request a new one.',
            template => 'user/reset_password.tt');
        $c->forward($c->view('TT'));
        return;
    }

    my $user = $c->model('DBEncy::User')->find({ id => $reset_record->user_id });
    unless ($user) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'reset_password',
            "User not found for reset token user_id=" . $reset_record->user_id);
        $c->stash(error_msg => 'Account not found.', template => 'user/reset_password.tt');
        $c->forward($c->view('TT'));
        return;
    }

    my $update_err;
    eval {
        my $now_str = DateTime->now->strftime('%Y-%m-%d %H:%M:%S');
        my $status  = $user->status || '';
        my %updates = ( password => $self->hash_password($new_password) );
        unless ($status eq 'suspended') {
            $updates{status}           = 'active';
            $updates{email_verified_at} = $now_str unless $user->email_verified_at;
        }
        $user->update(\%updates);
        $reset_record->update({ used_at => $now_str });

        my $ip = $c->req->address || 'unknown';
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'reset_password',
            "AUDIT: Password reset completed user_id=" . $user->id . " username='" . ($user->username || 'N/A') . "' ip=$ip");
    };
    $update_err = "$@" if $@;

    if ($update_err) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'reset_password',
            "Error resetting password: $update_err");
        $c->stash(error_msg => 'An error occurred. Please try again.',
            template => 'user/reset_password.tt', token => $token);
        $c->forward($c->view('TT'));
        return;
    }

    delete $c->session->{reset_token};
    delete $c->session->{reset_email};

    # Redirect to home if already logged in, otherwise to login page
    if ($c->session->{username}) {
        $c->flash->{success_msg} = 'Your password has been updated successfully.';
        $c->res->redirect($c->uri_for($home_path));
    } else {
        $c->flash->{success_msg} = 'Password reset successful. You can now log in with your new password.';
        $c->res->redirect($c->uri_for('/user/login'));
    }
}

sub change_password_request :Local {
    my ($self, $c) = @_;
    # Legacy route — redirect to the active forgot_password flow
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'change_password_request',
        'Legacy change_password_request accessed — redirecting to forgot_password');
    $c->res->redirect($c->uri_for('/user/forgot_password'));
}

sub do_change_password_request :Path('/do_change_password_request') :Args(0) {
    my ($self, $c) = @_;
    # Legacy route — redirect to the active forgot_password flow
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'do_change_password_request',
        'Legacy do_change_password_request accessed — redirecting to forgot_password');
    $c->res->redirect($c->uri_for('/user/forgot_password'));
}

sub admin_manage_roles :Local :Args(1) {
    my ($self, $c, $user_id) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'admin_manage_roles')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema       = $c->model('DBEncy');
    my $user         = $schema->resultset('User')->find($user_id);

    unless ($user) {
        $c->flash->{error_msg} = 'User not found.';
        $c->response->redirect($c->uri_for('/admin/users'));
        return;
    }

    my $admin_type   = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');
    my $sitename     = $c->session->{SiteName};
    my $admin_uid    = $c->session->{user_id};

    unless ($is_csc_admin) {
        my $site_obj = $schema->resultset('Site')->search({ name => $sitename })->single;
        if ($site_obj) {
            my $access = $schema->resultset('UserSiteRole')->search({
                user_id => $user_id,
                site_id => $site_obj->id,
            })->count;
            unless ($access) {
                $c->flash->{error_msg} = 'Access denied. You can only manage users in your site.';
                $c->response->redirect($c->uri_for('/admin/users'));
                return;
            }
        }
    }

    if ($c->req->method eq 'POST') {
        my @roles_arr      = $c->req->param('roles');
        my @new_site_names = $c->req->param('sitenames');
        my $roles_str      = join(',', @roles_arr);

        my @all_sites;
        eval {
            @all_sites = $is_csc_admin
                ? $schema->resultset('Site')->search({}, { order_by => 'name' })->all
                : $schema->resultset('Site')->search({ name => $sitename }, { order_by => 'name' })->all;
        };

        my %allowed_site_ids;
        for my $s (@all_sites) {
            $allowed_site_ids{$s->id} = $s->name;
        }

        eval {
            $user->update({ roles => $roles_str });

            my %new_site_ids_wanted;
            for my $sn (@new_site_names) {
                my $s = $schema->resultset('Site')->search({ name => $sn })->single;
                if ($s && exists $allowed_site_ids{$s->id}) {
                    $new_site_ids_wanted{$s->id} = 1;
                }
            }

            my @current_sr = $schema->resultset('UserSiteRole')->search(
                { user_id => $user_id, site_id => { -in => [keys %allowed_site_ids] } }
            )->all;
            my %current_site_ids;
            for my $sr (@current_sr) {
                $current_site_ids{$sr->site_id} = 1 if defined $sr->site_id;
            }

            for my $sid (keys %current_site_ids) {
                unless (exists $new_site_ids_wanted{$sid}) {
                    $schema->resultset('UserSiteRole')->search({
                        user_id => $user_id,
                        site_id => $sid,
                    })->delete;
                }
            }

            for my $sid (keys %new_site_ids_wanted) {
                unless (exists $current_site_ids{$sid}) {
                    for my $role (@roles_arr ? @roles_arr : ('normal')) {
                        eval {
                            $schema->resultset('UserSiteRole')->create({
                                user_id    => $user_id,
                                site_id    => $sid,
                                role       => $role,
                                granted_by => $admin_uid,
                            });
                        };
                    }
                }
            }
        };

        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_manage_roles',
                "Error updating roles for user_id=$user_id: $@");
            $c->flash->{error_msg} = "An error occurred while saving role changes: $@";
        } else {
            my $roles_ip = $c->req->address || 'unknown';
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_manage_roles',
                "AUDIT: Roles updated user_id=$user_id admin_id=$admin_uid roles='$roles_str' sites='" . join(',', @new_site_names) . "' ip=$roles_ip");
            $c->flash->{success_msg} = 'User roles and site access updated successfully.';
        }

        $c->response->redirect($c->uri_for('/user/edit_user', $user_id));
        return;
    }

    my $available_roles = $self->_load_available_roles($c, $is_csc_admin, $sitename);

    my @all_sites;
    my %user_site_ids;
    eval {
        @all_sites = $is_csc_admin
            ? $schema->resultset('Site')->search({}, { order_by => 'name' })->all
            : $schema->resultset('Site')->search({ name => $sitename }, { order_by => 'name' })->all;

        my @usr = $schema->resultset('UserSiteRole')->search(
            { user_id => $user_id },
            { columns => ['site_id'], distinct => 1 }
        )->all;
        for my $sr (@usr) {
            $user_site_ids{$sr->site_id} = 1 if defined $sr->site_id;
        }
    };

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_manage_roles',
        "Displaying role management form for user_id=$user_id");

    $c->stash(
        user            => $user,
        available_roles => $available_roles,
        is_csc_admin    => $is_csc_admin,
        all_sites       => \@all_sites,
        user_site_ids   => \%user_site_ids,
        template        => 'user/AdminManageRoles.tt',
    );
    $c->forward($c->view('TT'));
}

sub admin_role_list :Local :Args(0) {
    my ($self, $c) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'admin_role_list')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema       = $c->model('DBEncy');
    my $admin_type   = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');
    my $sitename     = $c->session->{SiteName};

    if ($c->req->method eq 'POST') {
        my $action      = $c->req->params->{action} || 'create';
        my $role_name   = $c->req->params->{role_name};
        my $description = $c->req->params->{description} || '';
        my $target_site = $c->req->params->{sitename} || $sitename;

        unless ($is_csc_admin || $target_site eq $sitename) {
            $c->flash->{error_msg} = 'Access denied. You can only manage roles for your own site.';
            $c->response->redirect($c->uri_for('/user/admin_role_list'));
            return;
        }

        if ($action eq 'create') {
            unless ($role_name && $role_name =~ /^[a-zA-Z][a-zA-Z0-9_]{1,49}$/) {
                $c->flash->{error_msg} = 'Invalid role name. Use letters, numbers, underscores (2-50 chars, start with a letter).';
                $c->response->redirect($c->uri_for('/user/admin_role_list'));
                return;
            }

            my @system_roles = qw(normal member editor developer admin);
            if (grep { $_ eq lc($role_name) } map { lc($_) } @system_roles) {
                $c->flash->{error_msg} = "Cannot create a custom role with a system role name: $role_name";
                $c->response->redirect($c->uri_for('/user/admin_role_list'));
                return;
            }

            eval {
                $schema->resultset('SiteRole')->create({
                    sitename       => $target_site,
                    role_name      => $role_name,
                    description    => $description,
                    is_system_role => 0,
                });
            };

            if ($@) {
                if ($@ =~ /duplicate|Duplicate/i) {
                    $c->flash->{error_msg} = "Role '$role_name' already exists for site '$target_site'.";
                } else {
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_role_list',
                        "Error creating role '$role_name' for site '$target_site': $@");
                    $c->flash->{error_msg} = "An error occurred while creating the role.";
                }
            } else {
                my $role_create_ip = $c->req->address || 'unknown';
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_role_list',
                    "AUDIT: Custom role created role='$role_name' site='$target_site' admin_id=" . ($c->session->{user_id} || 'unknown') . " admin='" . ($c->session->{username} || 'unknown') . "' ip=$role_create_ip");
                $c->flash->{success_msg} = "Role '$role_name' created successfully for site '$target_site'.";
            }
        }

        $c->response->redirect($c->uri_for('/user/admin_role_list'));
        return;
    }

    my @site_roles;
    eval {
        my $rs = $is_csc_admin
            ? $schema->resultset('SiteRole')->search({}, { order_by => ['sitename', 'role_name'] })
            : $schema->resultset('SiteRole')->search({ sitename => $sitename }, { order_by => 'role_name' });
        @site_roles = $rs->all;
    };

    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'admin_role_list',
            "Could not load site_roles: $@");
        $c->flash->{error_msg} = 'Could not load roles. The site_roles table may not exist yet.';
    }

    my @available_sites;
    eval {
        @available_sites = $is_csc_admin
            ? $schema->resultset('Site')->search({}, { order_by => 'name' })->all
            : $schema->resultset('Site')->search({ name => $sitename }, { order_by => 'name' })->all;
    };

    my @system_roles = qw(normal member editor developer admin WorkshopLeader);

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_role_list',
        "Displaying role list for sitename=$sitename is_csc_admin=$is_csc_admin");

    $c->stash(
        site_roles       => \@site_roles,
        system_roles     => \@system_roles,
        available_sites  => \@available_sites,
        is_csc_admin     => $is_csc_admin,
        sitename         => $sitename,
        template         => 'user/AdminRoleList.tt',
    );
    $c->forward($c->view('TT'));
}

sub admin_delete_site_role :Local :Args(1) {
    my ($self, $c, $role_id) = @_;
    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'admin_delete_site_role')) {
        $c->flash->{error_msg} = 'Access denied. Admin access required.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema       = $c->model('DBEncy');
    my $admin_type   = $admin_auth->get_admin_type($c);
    my $is_csc_admin = ($admin_type eq 'csc' || $admin_type eq 'special');
    my $sitename     = $c->session->{SiteName};

    my $role = $schema->resultset('SiteRole')->find($role_id);

    unless ($role) {
        $c->flash->{error_msg} = 'Role not found.';
        $c->response->redirect($c->uri_for('/user/admin_role_list'));
        return;
    }

    unless ($is_csc_admin || $role->sitename eq $sitename) {
        $c->flash->{error_msg} = 'Access denied. You can only delete roles for your own site.';
        $c->response->redirect($c->uri_for('/user/admin_role_list'));
        return;
    }

    if ($role->is_system_role) {
        $c->flash->{error_msg} = "Cannot delete system role '" . $role->role_name . "'.";
        $c->response->redirect($c->uri_for('/user/admin_role_list'));
        return;
    }

    my $role_name = $role->role_name;
    my $role_site = $role->sitename;

    eval {
        $role->delete;
    };

    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_delete_site_role',
            "Error deleting role_id=$role_id: $@");
        $c->flash->{error_msg} = "An error occurred while deleting the role.";
    } else {
        my $role_del_ip = $c->req->address || 'unknown';
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_delete_site_role',
            "AUDIT: Custom role deleted role='$role_name' site='$role_site' admin_id=" . ($c->session->{user_id} || 'unknown') . " admin='" . ($c->session->{username} || 'unknown') . "' ip=$role_del_ip");
        $c->flash->{success_msg} = "Role '$role_name' deleted successfully.";
    }

    $c->response->redirect($c->uri_for('/user/admin_role_list'));
}

sub _load_available_roles {
    my ($self, $c, $is_csc_admin, $sitename) = @_;

    my @default_roles = qw(normal member editor developer helpdesk admin);

    my @site_specific;
    eval {
        my $schema = $c->model('DBEncy');
        my $rs;
        if ($is_csc_admin) {
            $rs = $schema->resultset('SiteRole')->search(
                {},
                { order_by => ['sitename', 'role_name'] }
            );
        } else {
            $rs = $schema->resultset('SiteRole')->search(
                { sitename => $sitename },
                { order_by => 'role_name' }
            );
        }
        my %default_set = map { $_ => 1 } @default_roles;
        while (my $sr = $rs->next) {
            next if $default_set{ $sr->role_name };
            push @site_specific, {
                name     => $sr->role_name,
                sitename => $sr->sitename,
            };
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_load_available_roles',
            "Could not load site_roles (table may not exist): $@");
    }

    return {
        default_roles => \@default_roles,
        site_roles    => \@site_specific,
    };
}

=head2 prefs

GET  /user/prefs — all preferences for the logged-in user (JSON).
POST /user/prefs — merge { "prefs": { "calendar.site_colors": {...}, ... } }.

User data is stored in MariaDB (user_preferences table), not in git.

=cut

sub prefs :Local {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');

    my $user_id = $c->session->{user_id};
    unless ($user_id) {
        $c->response->status(401);
        $c->response->body(encode_json({ ok => JSON::false, error => 'Login required' }));
        return;
    }

    my $up = Comserv::Util::UserPreferences->new;

    if (($c->req->method || 'GET') eq 'GET') {
        my $prefs = $up->get_all($c, $user_id);
        $c->response->body(encode_json({
            ok    => JSON::true,
            prefs => $prefs,
        }));
        return;
    }

    if (($c->req->method || '') eq 'POST') {
        my $body_fh = $c->req->body;
        my $body    = $body_fh ? do { local $/; <$body_fh> } : '';
        my $data;
        eval { $data = decode_json($body) if $body };
        $data //= {};

        my $incoming = $data->{prefs};
        $incoming = { $data->{key} => $data->{value} }
            if !ref $incoming && $data->{key};

        unless ($incoming && ref $incoming eq 'HASH' && keys %$incoming) {
            $c->response->status(400);
            $c->response->body(encode_json({
                ok    => JSON::false,
                error => 'Expected JSON { prefs: { key: value, ... } }',
            }));
            return;
        }

        my $result = $up->set_many($c, $user_id, $incoming);
        if (!$result->{ok}) {
            $c->response->status(400);
        }
        $c->response->body(encode_json({
            ok    => $result->{ok} ? JSON::true : JSON::false,
            prefs => $result->{prefs} // {},
            ( $result->{error} ? (error => $result->{error}) : () ),
        }));
        return;
    }

    $c->response->status(405);
    $c->response->body(encode_json({ ok => JSON::false, error => 'Method not allowed' }));
}

sub _public_reset_link {
    my ($self, $c, $token) = @_;
    my $hostname = $c->stash->{HostName} // '';
    $hostname =~ s{/+$}{};
    if ($hostname =~ m{^https?://}) {
        return $hostname . '/user/reset_password?token=' . $token;
    }
    if ($hostname && $hostname =~ m{^[a-zA-Z0-9]}) {
        return 'https://' . $hostname . '/user/reset_password?token=' . $token;
    }
    return $c->uri_for('/user/reset_password', { token => $token });
}

# ── Security helpers ────────────────────────────────────────────────────────

# Shared throttle backed by the existing system_log table (see
# Comserv::Util::LoginThrottle for the exact rules). A test can inject a
# different store/clock with $c->stash->{login_throttle}.
# Account identity for the throttle: "uid:<id>" when the typed username or e-mail
# resolves to a user (so 'bob', 'BOB ' and 'bob@x.com' share one counter), else the
# trimmed, lower-cased text. A lookup error just falls back to the text.
sub _throttle_account {
    my ($self, $c, $typed) = @_;
    $typed = '' unless defined $typed;
    (my $t = $typed) =~ s/^\s+|\s+$//g;
    my $u = eval {
        my $col = $t =~ /@/ ? 'email' : 'username';
        my $rs  = $c->model('DBEncy::User');
        # exact text first, then lower-case (the DB collation is usually case-insensitive anyway)
        $rs->find({ $col => $t }) || (lc($t) ne $t ? $rs->find({ $col => lc $t }) : undef);
    };
    return ($u && defined $u->id) ? 'uid:' . $u->id : lc $t;
}

sub _login_throttle {
    my ($self, $c) = @_;
    return $c->stash->{login_throttle} if $c->stash->{login_throttle};
    my $store = Comserv::Util::LoginThrottle::DBStore->new(
        $c->model('DBEncy')->resultset('SystemLog'));
    return $c->stash->{login_throttle} = Comserv::Util::LoginThrottle->new(store => $store);
}

# Returns 1 if the email domain is on the disposable/throwaway list.
my %DISPOSABLE_DOMAINS = map { $_ => 1 } qw(
    mailinator.com guerrillamail.com guerrillamail.org guerrillamail.net
    guerrillamail.biz guerrillamail.de guerrillamail.info trashmail.com
    trashmail.at trashmail.io trashmail.me trashmail.net yopmail.com
    yopmail.fr yopmail.net yopmail.org sharklasers.com spam4.me
    dispostable.com throwam.com throwaway.email maildrop.cc
    mailnull.com mailnull.net 33mail.com spamgourmet.com spamgourmet.net
    spamgourmet.org discard.email mailnesia.com mailtemp.net
    fakeinbox.com fakemail.net mytemp.email tempinbox.com
    rambler.ru inbox.lv grr.la anonaddy.com
    temp-mail.org tempmail.com 10minutemail.com 10minutemail.net
    10minutemail.org guerrillam.com getairmail.com discard.email
    spamhereplease.com emailsensei.com mailsac.com
);

sub _is_disposable_email {
    my ($self, $email) = @_;
    return 0 unless $email && $email =~ /\@(.+)$/;
    my $domain = lc($1);
    return $DISPOSABLE_DOMAINS{$domain} ? 1 : 0;
}

__PACKAGE__->meta->make_immutable;

1;
