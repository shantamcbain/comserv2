package Comserv::Controller::Root;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use Template;
use Data::Dumper;
use DateTime;
use JSON;
use URI;
use FindBin '$Bin';
use Time::HiRes qw(gettimeofday);

use Comserv::Util::Logging;
use Comserv::Util::RequestTrace;
use Comserv::Util::ApkDownload;

# Cache-buster epoch for asset URLs (?v=...): set once per server start so
# browsers refetch CSS/JS after every restart/deploy (see Root::auto).
our $ASSET_EPOCH = 0;
use Comserv::Util::Git;
use Comserv::Util::ModelCatalog;
use Comserv::Util::SystemInfo;
use Comserv::Util::UserPreferences;

use constant IS_DEV_WORKTREE => ($Bin =~ m{\.comserv[/\\]worktrees[/\\]}) ? 1 : 0;

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

# Cache the RemoteDB config status so we don't hit the filesystem on every request.
# Refreshes every 5 minutes. Each Starman worker has its own copy (that's fine).
my $_remotedb_status       = undef;   # 'ok', 'missing', 'error', 'fallback'
my $_remotedb_last_checked = 0;
my $_REMOTEDB_TTL          = 300;     # seconds between re-checks

# Cache the static database-connection info (DBEncy / DBForager hosts) gathered
# for the debug display. This data comes from a fixed config hash
# (get_connection_info -> storage connect_info) and NEVER changes per request —
# yet auto re-reads and re-logs it on every single request. Under a client
# polling storm (e.g. chat heartbeat endpoints) that redundant per-request work
# is enough to peg the CPU. Cache it per worker, refresh every 5 minutes (and
# never let a transient failure wedge the cache). Each Starman worker owns its
# own copy; that's correct even on a multi-domain production host because the
# DB topology is the same for every domain served by this process.
my $_db_connections_cache   = undef;   # arrayref of { type, name, ip }
my $_db_connections_checked = 0;
my $_DB_CONN_TTL            = 300;     # seconds between re-reads

# Cache the per-site enabled-modules result (SiteModule + HostingAccount addon
# resolution) so the ~4-6 DB round-trips it costs don't run on EVERY request.
# This is the single biggest per-request DB cost for anonymous visitors, and
# under a high-latency DB link (e.g. production origin) it stacks up enough to
# blow past Cloudflare's origin timeout (HTTP 521). Keyed by SiteName; each
# Starman worker keeps its own copy. Only the site-wide (non-user-specific)
# portion is cached — per-user overrides/grants still run live below.
# Canonical module key: lower-case, trimmed, spaces/dashes -> underscore.
sub _module_key {
    my ($k) = @_;
    $k = '' unless defined $k;
    $k = lc $k;
    $k =~ s/^\s+|\s+$//g;
    $k =~ s/[\s-]+/_/g;
    return $k;
}
my %_site_modules_cache;              # sitename => { modules => {...}, at => epoch }
my $_SITE_MODULES_TTL      = 120;     # seconds between re-checks
my %_shop_flag_cache;                 # sitename => { val => 0|1, at => epoch }


# Add user_exists method
sub user_exists {
    my ($self, $c) = @_;
    return ($c->session->{username} && $c->session->{user_id}) ? 1 : 0;
}

# Add check_user_roles method
sub check_user_roles {
    my ($self, $c, $role) = @_;

    return 0 unless $self->user_exists($c);

    my $roles       = $c->session->{roles};
    my $user_groups = $c->session->{user_groups};

    if ($role eq 'admin') {
        return 1 if $c->session->{is_admin};

        if (ref($roles) eq 'ARRAY') {
            return 1 if grep { lc($_) eq 'admin' } @$roles;
        } elsif (defined $roles && !ref($roles)) {
            return 1 if $roles =~ /\badmin\b/i;
        }

        if (ref($user_groups) eq 'ARRAY') {
            return 1 if grep { lc($_) eq 'admin' } @$user_groups;
        } elsif (defined $user_groups && !ref($user_groups)) {
            return 1 if $user_groups =~ /\badmin\b/i;
        }

        return 0;
    }

    if (ref($roles) eq 'ARRAY') {
        return 1 if grep { lc($_) eq lc($role) } @$roles;
    } elsif (defined $roles && !ref($roles)) {
        return 1 if $roles =~ /\b\Q$role\E\b/i;
    }

    return 0;
}

# Flag to track if application start has been recorded
has '_application_start_tracked' => (
    is => 'rw',
    isa => 'Bool',
    default => 0
);

# Flag to track if theme CSS files have been generated
has '_theme_css_generated' => (
    is => 'rw',
    isa => 'Bool',
    default => 0
);

# True when any generated theme CSS under root/static/css/themes is absent.
sub _theme_css_files_missing {
    my ($self, $c) = @_;
    my $theme_model = eval { $c->model('ThemeConfig') };
    return 0 unless $theme_model;

    my $defs_path = $theme_model->can('get_theme_definitions_path')
        ? $theme_model->get_theme_definitions_path($c)
        : undef;
    return 0 unless $defs_path && -f $defs_path;

    my $config_data = eval {
        use File::Slurp qw(read_file);
        JSON::decode_json(read_file($defs_path));
    };
    return 0 unless $config_data && ref $config_data->{themes} eq 'HASH';

    my $theme_dir = $theme_model->can('get_theme_css_directory')
        ? $theme_model->get_theme_css_directory($c)
        : $c->path_to('root', 'static', 'css', 'themes');

    for my $theme_name (keys %{ $config_data->{themes} }) {
        return 1 unless -f "$theme_dir/$theme_name.css";
    }
    return 0;
}

BEGIN { extends 'Catalyst::Controller' }

__PACKAGE__->config(namespace => '');

sub get_server_ip :Private {
    my ($self, $c) = @_;
    
    # Check if running in Docker container
    if (-f '/.dockerenv' || -f '/run/.containerenv') {
        # Get container's IP address
        my $ip = `hostname -i | awk '{print \$1}'`;
        chomp($ip);
        return $ip || 'unknown';
    }
    
    # Fallback to host IP for non-containerized environments
    my $ip = `ip route get 1.1.1.1 | awk '{print \$7; exit}'`;
    chomp($ip);
    
    return $ip || 'unknown';
}

# Flatten debug_msg for templates. TT2 presents Perl arrayrefs as LIST, so
# pagetop's "ref == 'ARRAY'" check fails and the template stringifies to ARRAY(0x...).
sub _debug_msg_stringify {
    my ($self, $item) = @_;
    return '' unless defined $item;
    return $item unless ref($item);
    if (ref($item) eq 'ARRAY') {
        return join('; ', grep { defined && $_ ne '' } map { $self->_debug_msg_stringify($_) } @$item);
    }
    if (ref($item) eq 'HASH') {
        return eval { encode_json($item) } // Dumper($item);
    }
    return "$item";
}

sub _normalize_debug_msg {
    my ($self, $c) = @_;
    my $dm = $c->stash->{debug_msg};
    return if !defined $dm;

    my @raw = ref($dm) eq 'ARRAY' ? @$dm : ($dm);
    my @flat = grep { defined $_ && $_ ne '' } map { $self->_debug_msg_stringify($_) } @raw;

    if (@flat) {
        $c->stash->{debug_msg} = \@flat;
    } else {
        delete $c->stash->{debug_msg};
    }
}

# Auto method to set up common stash variables for all requests
sub auto :Private {
    my ($self, $c) = @_;

    # Cheap assets and probe URLs must not run site/DB auto (~1s+). One HTML
    # page pulls many /static/js files; on a single worker that serializes into
    # minutes when mixed with WAN scanners.
    # cgi-bin/: old Perl CGI URLs hit by crawlers (Oct 19 2026 522 outage);
    # answered by Controller::LegacyCgi with no site/session/DB/theme work.
    my $path = $c->req->path // '';
    # camera_frame is polled ~10/s. This skip is only the heavy site/DB auto.
    # PrinterLan::camera_frame calls _camera_site_for before it reads a file
    # and returns 403 when session SiteName is missing or does not equal the
    # printer row sitename.
    if ($path =~ m{^3d/printer_lan/camera_frame(?:/|$)}) {
        my $username = $c->session->{username} // '';
        my $roles = $c->session->{roles} // [];
        my $is_admin = 0;
        if (ref($roles) eq 'ARRAY') {
            $is_admin = grep { lc($_) eq 'admin' } @$roles;
        } elsif (!ref($roles) && $roles) {
            $is_admin = ($roles =~ /\badmin\b/i) ? 1 : 0;
        }
        unless ($username && $is_admin) {
            $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
            return 0;
        }
        return 1;
    }
    if ($path =~ m{^(?:cgi-bin(?:/|$)|static/|favicon(?:/|$)|robots\.txt$|sitemap\.xml$|ads\.txt$|llms\.txt$|\.well-known/)}) {
        return 1;
    }

    # External monitoring trigger endpoints (hardware_monitor run/watchdog/
    # report_down/report_error/ingest) are called by the cron script on proxmox720
    # (and other nodes) WITHOUT a browser session, so they MUST skip the admin-role
    # gate below. Per-endpoint token checks live in the controller. Placed FIRST so
    # it runs before LAYER 0.
    if ($c->req->path =~ m{^admin/hardware_monitor/(?:run|watchdog|report_down|report_error|ingest)(?:/|$)}) {
        return 1;
    }

    # Logging-audit cron trigger (admin/logging_audit/run) is hit by the same
    # external cron WITHOUT a browser session, so it must skip the admin-role gate
    # (token check lives in the controller, mirrors hardware_monitor.run).
    if ($c->req->path =~ m{^admin/logging_audit/run(?:/|$)}) {
        return 1;
    }

    # LAYER 0: Require admin role for sensitive paths
    # site (full Site Management), themetest, Weather configuration (+ related write/test
    # endpoints) — guests must never reach these (CSC-20260831-3242 / 6513 / 4599).
    if ($c->req->path =~ m{^(?:debug|setup|admin|log|proxmox|remotedb|ai/admin|ENCY/(?:edit|add)|site(?:/|$)|themetest|file/admin|Weather/(?:configuration|test_config|save_configuration|poll|test_location|lookup_postal)(?:/|$))}) {
        # Editors and developers use preview. Guests still hit the login redirect.
        # Pages::preview_body checks the role again.
        my $preview_ok = $c->req->path =~ m{^admin/pages/preview(?:/|$)}
            && ( $c->check_user_roles('admin')
              || $c->check_user_roles('developer')
              || $c->check_user_roles('editor') );
        unless ( $preview_ok || ( $c->user_exists && $c->check_user_roles('admin') ) ) {
            # A JSON/XHR caller (the Git dashboard's fetch handlers) must never be
            # answered with a 302 to an HTML login page: the browser follows it,
            # fetch().json() throws "Unexpected token '<'", and the button looks
            # dead. 2026-11-03: this is exactly why "Update all from main" seemed
            # not to work on an expired session. Return JSON 403 instead; normal
            # page GETs keep the redirect.
            my $wants_json = (($c->req->header('Accept') // '') =~ m{application/json}i)
                          || (($c->req->header('X-Requested-With') // '') =~ m{XMLHttpRequest}i);
            if ($wants_json && $c->req->method ne 'GET') {
                $c->response->status(403);
                $c->response->content_type('application/json');
                $c->response->body(
                    '{"success":false,"error":"Administrator access required: your session expired. '
                  . 'Sign in again, then reload the page."}');
                return 0;
            }
            $c->response->redirect($c->uri_for('/user/login'));
            return 0;
        }
    }

    # LAYER 0b: Login required for staff/internal pages (any authenticated user)
    # IT infra docs + hosted tenant inventory (CSC-20260831-2970 / 1151).
    if ($c->req->path =~ m{^(?:it(?:/|$)|hosted(?:/|$))}i) {
        unless ($c->user_exists) {
            $c->response->redirect($c->uri_for('/user/login'));
            return 0;
        }
    }

    # Skip everything for health checks and monitoring endpoints immediately
    # This prevents creating session files for Docker health checks
    # Catalyst req->path has NO leading slash (cf. admin/hardware_monitor above).
    # A '^/health' match never fired, so Docker healthchecks ran the rest of auto().
    if ($c->req->path =~ m{^/?health(?:/|$)}) {
        return 1;
    }

    # ttyd reverse proxy (all subpaths: /ws, /token, static assets)
    if ($c->req->path =~ m{^admin/ttyd-proxy(?:/|$)}) {
        $c->go('Admin', 'ttyd_proxy');
        return 0;
    }

    # Dev workstation preview proxy (production → workstation :3001).
    # Call proxy_dispatch directly — $c->go from auto re-dispatches and can recurse on Admin _BEGIN/_END.
    if ($c->req->path =~ m{^admin/dev-preview/site(?:/|$)}) {
        eval { require Comserv::Util::DevPreview; Comserv::Util::DevPreview::maybe_apply_preview_session($c) };
        Comserv::Util::DevPreview::proxy_dispatch($c);
        return 0;
    }

    # Signed preview session from production proxy or direct ?_dvpt= link
    eval { require Comserv::Util::DevPreview; Comserv::Util::DevPreview::maybe_apply_preview_session($c) };

    $c->stash->{is_dev_server} = IS_DEV_WORKTREE;
    # Branch identity for worktree favicon (Header.tt renders /favicon/branch/<name>)
    $c->stash->{git_branch} = IS_DEV_WORKTREE
        ? Comserv::Util::SystemInfo->get_app_workflow($c->config->{home})
        : '';

    # Cache-busting version for CSS/JS asset URLs (?v=... in js_load.tt).
    # Set on EVERY request here — previously it was only set inside the
    # site-setup failure branch, so normal pages served ?v=20260712 forever and
    # browsers cached stale JS (fixed Start/Done handlers looked "not applied"
    # on pages that weren't hard-refreshed). Server start time keeps the URL
    # stable across requests (good for caching) but changes on every app
    # restart/deploy, which is exactly when assets change.
    $c->stash->{css_v} = ($Comserv::Controller::Root::ASSET_EPOCH ||= time());

    # Canonical clock: UTC storage + viewer TZ for | user_time TT filter
    # (Comserv::Util::AppTime). Fail-soft — never block the request.
    eval {
        require Comserv::Util::AppTime;
        Comserv::Util::AppTime->inject_request($c);
        1;
    };

    # LAYER 1: Auto Method Protection - wrap entire method in error handling
    eval {
        # Skip setup redirect for setup pages themselves and static assets
        # Note: $c->req->path returns path WITHOUT leading slash (e.g., "setup/k8s-secrets")
        unless ($c->req->path =~ m{^/?setup(?:/|$)} || $c->req->path =~ m{^/?static/}) {
            # Check RemoteDB configuration status — cached per worker to avoid hitting
            # the filesystem (K8s secrets, db_config.json) on every single request.
            my $now = time();
            if (!defined $_remotedb_status || ($now - $_remotedb_last_checked) > $_REMOTEDB_TTL) {
                eval {
                    require Comserv::Model::RemoteDB;
                    my $remotedb = Comserv::Model::RemoteDB->from_context($c);
                    $remotedb->_load_config() if ref $remotedb;
                    $_remotedb_status = ($remotedb && ref($remotedb))
                        ? ($remotedb->{configuration_status} // 'ok')
                        : 'ok';
                };
                if ($@) {
                    $_remotedb_status = 'ok';
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto',
                        "Error checking RemoteDB configuration status: $@");
                }
                $_remotedb_last_checked = $now;
            }

            if ($_remotedb_status =~ /^(MISSING|ERROR)$/) {
                if ($c->config->{debug} || $ENV{COMSERV_DEV_MODE}) {
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto',
                        "Dev mode: redirecting to K8s secrets setup (status: $_remotedb_status)");
                    $c->response->redirect($c->uri_for('/setup/k8s-secrets'));
                    $c->detach();
                    return 0;
                } else {
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'auto',
                        "Production mode: returning 503 - database configuration required (status: $_remotedb_status)");
                    $c->response->status(503);
                    $c->response->body('Service Unavailable: Database configuration required. Contact administrator.');
                    $c->detach();
                    return 0;
                }
            }
        }

        # CRITICAL: Capture debug parameter from URL query string
        # URL format: http://host/path?debug=1 activates debug mode
        #             http://host/path?debug=0 deactivates debug mode
        my $debug_param = $c->req->params->{debug};
        if (defined $debug_param) {
            if ($debug_param eq '1') {
                $c->session->{debug_mode} = 1;
                $c->stash->{debug} = 1;
            } elsif ($debug_param eq '0') {
                $c->session->{debug_mode} = 0;
                $c->stash->{debug} = 0;
            }
        } else {
            # Ensure debug mode matches session or defaults to off
            $c->session->{debug_mode} = 0 unless defined $c->session->{debug_mode};
            $c->stash->{debug} = $c->session->{debug_mode};
        }
        
        # Set up site name for theme resolution
            my $SiteName = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';

        # css_v is set once per server start at the top of auto() (ASSET_EPOCH);
        # do NOT reset it per-request or browsers cache stale JS/CSS.

        # Determine request domain (host without port) and non-standard port
        my $req_host = $c->req->uri->host;   # strips port already
        my $req_port = $c->req->uri->port;
        $c->stash->{req_port} = ($req_port && $req_port != 80 && $req_port != 443) ? $req_port : 0;

        eval {
            local $SIG{ALRM} = sub { die "Theme fetch timeout\n"; };
            alarm(3);  # 3 second timeout for theme fetch
            my $theme_name = $c->model('ThemeConfig')->get_site_theme($c, $SiteName);
            $c->stash->{theme_name} = $theme_name;
            # Favicon priority: domain-specific → site-specific → default (handled in template)
            my $domain_favicon = $c->model('ThemeConfig')->get_domain_favicon($c, $req_host);
            my $site_favicon   = $c->model('ThemeConfig')->get_site_favicon($c, $SiteName);
            $c->stash->{site_favicon} = $domain_favicon || $site_favicon || '';
            # Page-area favicon from the theme system (theme_definitions.json
            # -> "page_favicons" URL-regex map). Highest tab-icon priority in
            # Header.tt; controllers may override via $c->stash->{page_favicon}.
            my $page_favicon = $c->model('ThemeConfig')->get_page_favicon($c, $c->req->path);
            $c->stash->{page_favicon} = $c->stash->{page_favicon} || $page_favicon || '';
            # Stash theme primary colour (stripped of #) for port-favicon background
            my $theme_data  = $c->model('ThemeConfig')->get_theme($c, $theme_name) || {};
            my $theme_vars  = $theme_data->{variables} || {};
            my $bg_raw      = $theme_vars->{'primary-color'} || $theme_vars->{'background-color'} || '#ccffff';
            (my $bg_hex = $bg_raw) =~ s/^#//;
            $c->stash->{favicon_bg_color} = $bg_hex;
            # Flag whether this theme has a background image so templates can
            # add the 'has-bg-image' body class, which theme-overrides.css uses
            # to make all structural containers transparent.
            my $bg_img = $theme_vars->{'background-image'} || '';
            $c->stash->{has_bg_image} = ($bg_img && $bg_img ne 'none') ? 1 : 0;
            alarm(0);
        };
        alarm(0);  # Make sure alarm is cancelled
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto',
                "Theme fetch timed out or failed: $@. Using default theme.");
            $c->stash->{theme_name} = 'default';
        }

        # Per-user theme override (DB) — site theme remains the default when unset
        if ($c->session->{user_id}) {
            eval {
                my $override = Comserv::Util::UserPreferences->new->get(
                    $c, $c->session->{user_id}, 'ui.theme_override'
                );
                if (defined $override && $override ne '') {
                    my $themes = $c->model('ThemeConfig')->get_all_themes($c) || {};
                    if ($override eq 'default' || (ref $themes eq 'HASH' && exists $themes->{$override})) {
                        $c->stash->{theme_name}         = $override;
                        $c->stash->{user_theme_override} = 1;
                    }
                }
            };
        }
        
        # Set up user information for templates
        # Check both Catalyst auth system and session-based auth
        my $user_logged_in = 0;
        my $username = '';
        my $user_id = '';
        my $user_roles = [];
        my $is_admin = 0;
        
        if ($self->user_exists($c)) {
            # Session-based authentication — never call $c->user to avoid DB lookup clearing session
            $user_logged_in = 1;
            $username   = $c->session->{username};
            $user_id    = $c->session->{user_id};
            $user_roles = $c->session->{roles} || [];
            # Normalise roles to always be an array ref
            if (!ref $user_roles) {
                $user_roles = [ map { s/^\s+|\s+$//gr } split /,/, $user_roles ];
                $c->session->{roles} = $user_roles;
            }
        }
        
        # Check admin status
        if ($user_logged_in) {
            $is_admin = $self->check_user_roles($c, 'admin');

            # If not admin from global roles, check UserSiteRole for the current site.
            # This allows site-specific admins to get admin privileges without re-login.
            if (!$is_admin && $user_id) {
                eval {
                    my $site_name_check = $c->stash->{SiteName} || $c->session->{SiteName} || '';
                    if ($site_name_check && lc($site_name_check) ne 'csc') {
                        my $site_obj = $c->model('DBEncy')->resultset('Site')
                            ->search({ name => $site_name_check })->single;
                        if ($site_obj) {
                            my $site_admin_count = $c->model('DBEncy')->resultset('UserSiteRole')->search({
                                user_id   => $user_id,
                                site_id   => $site_obj->id,
                                role      => { -like => 'admin' },
                                is_active => 1,
                            })->count;
                            unless ($site_admin_count) {
                                my $hosting = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search({
                                    sitename => $site_name_check,
                                }, { rows => 1 })->single;
                                if ($hosting && $hosting->contact_email) {
                                    my $user_obj = $c->model('DBEncy')->resultset('User')->find($user_id);
                                    if ($user_obj && lc($user_obj->email) eq lc($hosting->contact_email)) {
                                        $c->model('DBEncy')->resultset('UserSiteRole')->find_or_create({
                                            user_id   => $user_id,
                                            site_id   => $site_obj->id,
                                            role      => 'admin',
                                        }, {
                                            key => 'user_site_role_unique',
                                            values => { granted_by => 1, is_active => 1 },
                                        });
                                        $site_admin_count = 1;
                                    }
                                }
                            }
                            if ($site_admin_count) {
                                $is_admin = 1;
                                $c->session->{is_admin} = 1;
                                unless (grep { lc($_) eq 'admin' } @$user_roles) {
                                    push @$user_roles, 'admin';
                                    $c->session->{roles} = $user_roles;
                                }
                                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto',
                                    "UserSiteRole admin granted for $username on site $site_name_check");
                            }
                        } else {
                            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto',
                                "Site not found in Site table: $site_name_check (user: $username)");
                        }
                    }
                };
                if ($@) {
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'auto',
                        "UserSiteRole check failed for $username: $@");
                }
            }
        }
        
        # Set stash variables
        $c->stash->{username} = $username;
        $c->stash->{user_id} = $user_id;
        $c->stash->{user_roles} = $user_roles;
        $c->stash->{is_admin} = $is_admin;
        # Admin-only banner when the app database is not on its primary connection
        # (RemoteDB same-server fallback, todo 2836). Names connection + host, never a password.
        $c->stash->{db_fallback_warning} = $is_admin
            ? (eval { require Comserv::Model::RemoteDB; Comserv::Model::RemoteDB->selection_warning('ency') })
            : undef;
        # Global admin by the STORED users.roles (session roles include site roles
        # merged at login). Used for links to global-only pages such as
        # /admin/role_permissions. One PK lookup, only for admins.
        $c->stash->{is_global_admin} = 0;
        if ($is_admin && $user_id) {
            $c->stash->{is_global_admin} = eval {
                require Comserv::Util::AccessCheck;
                Comserv::Util::AccessCheck->is_global_admin($c->model('DBEncy'), $user_id)
            } ? 1 : 0;
        }

        # Durable CSC-admin capability flag for the site switcher.
        # AdminAuth->is_csc_admin() returns false once a CSC admin has *switched*
        # their active site away from 'CSC' — which would hide the switcher and
        # trap them. So: capture it as a durable session flag that is SET (never
        # cleared) the moment AdminAuth confirms CSC admin status. Existing
        # sessions that predate this code get it on their next CSC-scoped request.
        if (!$c->session->{is_csc_admin}) {
            eval {
                require Comserv::Util::AdminAuth;
                my $aa = Comserv::Util::AdminAuth->new;
                if ($aa->can('is_csc_admin')) {
                    $c->session->{is_csc_admin} = $aa->is_csc_admin($c) ? 1 : 0;
                }
            };
        }
        # Safety net: if the durable flag is somehow still unset but the live
        # AdminAuth check passes (e.g. first request as CSC before session write
        # committed), derive it for THIS request so the switcher still renders.
        my $live_csc = 0;
        eval {
            require Comserv::Util::AdminAuth;
            $live_csc = Comserv::Util::AdminAuth->new->is_csc_admin($c) ? 1 : 0
                if Comserv::Util::AdminAuth->can('is_csc_admin');
        };
        my $effective_csc = ($c->session->{is_csc_admin} || $live_csc) ? 1 : 0;
        $c->stash->{is_csc_admin} = $effective_csc;

        # Expose the full list of SiteNames for the CSC-admin site switcher.
        # Only populated for CSC admins so the switcher can render a complete
        # dropdown; non-admins never see it and pay no query cost.
        if ($c->stash->{is_csc_admin}) {
            eval {
                my @names;
                my $sites = $c->model('Site')->get_all_sites($c) || [];
                for my $s (@$sites) {
                    push @names, $s->name if $s->can('name') && defined $s->name;
                }
                $c->stash->{all_site_names} = \@names if @names;
            };
        }
        $c->stash->{is_editor} = ($user_logged_in && grep { /^(admin|editor|developer)$/i } @$user_roles) ? 1 : 0;
        $c->stash->{user_logged_in} = $user_logged_in;

        # AI Code Editor float widget — same gate as AI.pm _editor_enabled
        eval {
            my $cfg = $c->model('AI')->config;
            $c->stash->{show_code_editor_widget} = ($cfg && $cfg->_editor_enabled($c)) ? 1 : 0;
        };
        $c->stash->{show_code_editor_widget} //= 0;

        # Restore backward compatibility for c.stash.dbi
        $c->stash->{dbi} = Comserv::Util::LegacyDBIWrapper->new($c);

        # Initialize navigation variables with defaults to prevent template crashes
        $c->stash->{main_pages} = [];
        $c->stash->{member_pages} = [];
        $c->stash->{coop_pages} = [];
        $c->stash->{it_pages} = [];
        $c->stash->{helpdesk_pages} = [];
        $c->stash->{hosted_pages} = [];
        $c->stash->{main_links} = [];
        $c->stash->{member_links} = [];
        $c->stash->{coop_links} = [];
        $c->stash->{it_links} = [];
        $c->stash->{helpdesk_links} = [];
        $c->stash->{hosted_links} = [];
        $c->stash->{show_hosted_nav} = 0;
        # show_features_nav set in begin + after populate (CSC-only public menu)
        $c->stash->{admin_pages} = [];
        $c->stash->{admin_links} = [];
        $c->stash->{private_links} = [];
        $c->stash->{navigation_error} = '';
        
        # Set up navigation data
        my $site_name = $c->stash->{SiteName} || 'All';
        my $nav_controller = $c->controller('Navigation');
        
        if ($nav_controller) {
            # Wrap navigation setup with timeout to prevent hanging if database is unreachable
            eval {
                local $SIG{ALRM} = sub { die "Navigation setup timeout\n"; };
                alarm(5);  # 5 second timeout for navigation setup
                
                # Ensure navigation tables exist and populate navigation data
                $nav_controller->populate_navigation_data($c);
                
                alarm(0);  # Cancel alarm on success
            };
            alarm(0);  # Make sure alarm is cancelled

            # CSC public Features menu — set outside populate eval (cheap; not link-cache data)
            {
                my $sn_lc = lc( $c->stash->{SiteName} || $c->session->{SiteName} || '' );
                $c->stash->{show_features_nav} = ( $sn_lc eq 'csc' ) ? 1 : 0;
            }
            
            if ($@) {
                if ($@ =~ /timeout/i) {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto',
                        "Navigation setup timed out (database connectivity issue). Continuing without navigation data.");
                    # Set empty navigation data to allow page to render
                    $c->stash->{main_pages} = [];
                    $c->stash->{member_pages} = [];
                    $c->stash->{coop_pages} = [];
                    $c->stash->{it_pages} = [];
                    $c->stash->{helpdesk_pages} = [];
                    $c->stash->{hosted_pages} = [];
                    $c->stash->{main_links} = [];
                    $c->stash->{member_links} = [];
                    $c->stash->{coop_links} = [];
                    $c->stash->{it_links} = [];
                    $c->stash->{helpdesk_links} = [];
                    $c->stash->{hosted_links} = [];
                    $c->stash->{navigation_error} = "Database connection failed. Navigation unavailable.";
                } else {
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'auto',
                        "Navigation setup error: $@");
                }
            }
            
            # Only get menu items if navigation setup succeeded (no timeout)
            unless ($@) {
                # Get main menu items
                $c->stash->{main_pages} = $nav_controller->get_pages($c, 'Main', $site_name);
                $c->stash->{member_pages} = $nav_controller->get_pages($c, 'Member', $site_name);
                $c->stash->{coop_pages} = $nav_controller->get_pages($c, 'Coop', $site_name);
                $c->stash->{it_pages} = $nav_controller->get_pages($c, 'IT', $site_name);
                $c->stash->{helpdesk_pages} = $nav_controller->get_pages($c, 'HelpDesk', $site_name);
                $c->stash->{hosted_pages} = $nav_controller->get_pages($c, 'Hosted', $site_name);
                
                # Merged public + user-private links (preserve can_edit / owner metadata)
                $c->stash->{main_links} = $nav_controller->get_merged_menu_links($c, 'Main_links', $site_name);
                $c->stash->{member_links} = $nav_controller->get_merged_menu_links($c, 'Member_links', $site_name);
                $c->stash->{coop_links} = $nav_controller->get_merged_menu_links($c, 'COOP_links', $site_name);
                $c->stash->{it_links} = $nav_controller->get_merged_menu_links($c, 'IT_links', $site_name);
                $c->stash->{helpdesk_links} = $nav_controller->get_merged_menu_links($c, 'HelpDesk_links', $site_name);
                $c->stash->{hosted_links} = $nav_controller->get_merged_menu_links($c, 'Hosted_links', $site_name);
                $c->stash->{weather_links} = $nav_controller->get_merged_menu_links($c, 'Weather_links', $site_name);
                
                # Get admin data if user is admin
                if ($c->stash->{is_admin}) {
                    $c->stash->{admin_pages} = $nav_controller->get_admin_pages($c, $site_name);
                    my $admin_merged = $nav_controller->get_merged_menu_links(
                        $c, 'Admin_links', $site_name
                    );
                    $c->stash->{admin_links} = $admin_merged;
                    $c->stash->{admin_submenu_links} = $nav_controller->filter_menu_links_by_submenu(
                        $admin_merged, 'admin_links', 'admin_links', $c, $site_name
                    );
                    $c->stash->{admin_top_links} = $nav_controller->filter_menu_links_by_submenus(
                        $admin_merged, [qw(top cms_pages)], $c, $site_name
                    );
                    $c->stash->{admin_links_by_submenu} = $nav_controller->group_menu_links_by_submenu(
                        $admin_merged, 'Admin_links', $c, $site_name
                    );
                    $c->stash->{admin_custom_submenu_sections} = $nav_controller->get_custom_submenu_sections(
                        $c, 'Admin_links', $site_name
                    );
                }
                
                # Private links for user dropdown — always load full list (any site scope).
                if ($c->stash->{user_logged_in}) {
                    my $private = $nav_controller->get_all_private_links_for_user(
                        $c, $c->session->{username}
                    );
                    $c->stash->{private_links} = $private;
                    if ( $c->stash->{is_admin} ) {
                        $c->stash->{admin_private_links} = [
                            grep { ( $_->{category} // '' ) eq 'Admin_links' } @$private
                        ];
                    }
                }
            }
            
            # Get navigation items from the new navigation system (showing private items only to logged-in users)
            # Temporarily commented out to restore login functionality
            # eval {
            #     my $user_logged_in = $c->stash->{user_logged_in} || 0;
            #     if ($nav_controller->can('get_navigation_tree')) {
            #         $c->stash->{navigation_main} = $nav_controller->get_navigation_tree($c, 'Main', $user_logged_in);
            #         $c->stash->{navigation_member} = $nav_controller->get_navigation_tree($c, 'Member', $user_logged_in);
            #         $c->stash->{navigation_coop} = $nav_controller->get_navigation_tree($c, 'Coop', $user_logged_in);
            #         $c->stash->{navigation_it} = $nav_controller->get_navigation_tree($c, 'IT', $user_logged_in);
            #         $c->stash->{navigation_helpdesk} = $nav_controller->get_navigation_tree($c, 'HelpDesk', $user_logged_in);
            #         $c->stash->{navigation_hosted} = $nav_controller->get_navigation_tree($c, 'Hosted', $user_logged_in);
            #         
            #         # Get admin navigation if user is admin
            #         if ($c->stash->{is_admin}) {
            #             $c->stash->{navigation_admin} = $nav_controller->get_navigation_tree($c, 'Admin', $user_logged_in);
            #         }
            #     }
            # };
            # if ($@) {
            #     $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'auto',
            #         "Error loading new navigation system: $@");
            # }
            
            # Debug logging for menu data
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto',
                "Menu data loaded for site '$site_name': " .
                "main_pages=" . (@{$c->stash->{main_pages} || []} . " items, ") .
                "main_links=" . (@{$c->stash->{main_links} || []} . " items, ") .
                "user_logged_in=" . ($c->stash->{user_logged_in} ? 'yes' : 'no') . ", " .
                "is_admin=" . ($c->stash->{is_admin} ? 'yes' : 'no')
            );
        } else {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'auto',
                "Navigation controller not found - menus will be empty");
        }

        # Load enabled_modules for current SiteName from site_modules table.
        # Populates $c->stash->{enabled_modules} as a hashref: module_name => 1/0
        # Templates gate content with: [% IF c.stash.enabled_modules.planning %]
        eval {
            my $mod_site = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
            my %enabled;
            my $hosting;

            # Site-wide module resolution (SiteModule + HostingAccount addons) is
            # identical for every visitor to a site and costs several DB round-trips,
            # so cache it per-worker with a short TTL. Per-user overrides/grants
            # below always run live against the fresh copy.
            my $now_sm  = time();
            my $cache   = $_site_modules_cache{$mod_site};
            if ($cache && ($now_sm - $cache->{at}) < $_SITE_MODULES_TTL) {
                %enabled = %{ $cache->{modules} };
            } else {
                my @site_mods = $c->model('DBEncy')->resultset('SiteModule')->search(
                    { -or => [
                        { sitename => $mod_site },
                        { sitename => lc($mod_site) },
                        { sitename => uc($mod_site) },
                        \[ 'LOWER(sitename) = ?', lc($mod_site) ],
                    ] },
                    { columns  => [qw(module_name enabled)] }
                )->all;
                for my $row (@site_mods) {
                    my $k = _module_key($row->module_name);
                    next unless length $k;
                    # Any enabled row for the key wins over a disabled duplicate.
                    $enabled{$k} = ($enabled{$k} || ($row->enabled ? 1 : 0)) ? 1 : 0;
                }

                # Hosting requested_* column historically named "addons"; treat as site features.
                $hosting = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search({
                    -or => [
                        { sitename => $mod_site },
                        { sitename => lc($mod_site) },
                        { sitename => uc($mod_site) },
                        \[ 'LOWER(sitename) = ?', lc($mod_site) ],
                    ]
                }, { rows => 1 })->single;
                if ($hosting && $hosting->requested_addons) {
                    my @addons = split(/\s*,\s*/, $hosting->requested_addons);
                    for my $a (@addons) {
                        my $lc_addon = _module_key($a);
                        # Brew / Beekeeping: site_modules (or Brew/BMaster / brew.*)
                        # only — never from hosting requested_addons. Skip BEFORE
                        # the generic enable so a missing row cannot re-open them.
                        if ($lc_addon eq 'brew' || $lc_addon eq 'brewhouse'
                            || $lc_addon eq 'beekeeping' || $lc_addon eq 'apiary'
                            || $lc_addon eq 'bmaster') {
                            next;
                        }
                        $enabled{$lc_addon} = 1 unless exists $enabled{$lc_addon};
                        if ($lc_addon eq 'printing_3d' || $lc_addon eq '3d') {
                            $enabled{'3d'} = 1 unless exists $enabled{'3d'};
                            $enabled{'printing_3d'} = 1 unless exists $enabled{'printing_3d'};
                        }
                        if ($lc_addon eq 'workshops' || $lc_addon eq 'workshop') {
                            $enabled{'workshop'} = 1 unless exists $enabled{'workshop'};
                            $enabled{'workshops'} = 1 unless exists $enabled{'workshops'};
                        }
                    }
                }

                # Store a copy so later per-request mutation can't corrupt the cache.
                $_site_modules_cache{$mod_site} = { modules => { %enabled }, at => $now_sm };
            }

            # Brew feature: brew.* host / Brew sitename, or site_modules.brew=1.
            # Brew is a site FEATURE (not a paid "addon" gate). Hosting requested_addons
            # must not auto-enable brew (see skip above) — that leaked Brew nav onto 3d.
            my $req_host = $c->req->uri->host || '';
            $req_host =~ s/^www\.//i;
            my $is_brew_host = ($req_host =~ /^brew\./i) ? 1 : 0;
            $c->stash->{is_brew_host} = $is_brew_host;

            if ($is_brew_host || lc($mod_site) eq 'brew') {
                $enabled{brew} = 1;
                $enabled{accounting} = 1 unless exists $enabled{accounting};
            }

            # Nav/templates still read brew_addon_active (legacy stash key).
            if ($enabled{brew}) {
                $c->stash->{brew_addon_active} = 1;
                $c->stash->{brew_feature_active} = 1;
            }

            # Per-user grants from user_module_access. enabled_modules is the UNION
            # of site modules and the user's own modules (CSC-20260909-2862), so a
            # granted row adds a module; a granted=0 row no longer removes a
            # module the site itself has turned on.
            if ($c->session->{username}) {
                my @overrides = $c->model('DBEncy')->resultset('UserModuleAccess')->search({
                    username => $c->session->{username},
                    -or => [ { sitename => $mod_site }, \[ 'LOWER(TRIM(sitename)) = ?', lc($mod_site) ] ],
                })->all;
                for my $ov (@overrides) {
                    my $k = _module_key($ov->module_name);
                    next unless length $k && $ov->granted;
                    $enabled{$k} = 1;
                }
            }

            # Apply per-user service grants from membership_service_access
            # (e.g. beekeeping access granted by purchasing a BMaster membership plan)
            if ($c->session->{user_id}) {
                # Case/whitespace-insensitive: session SiteName casing and sites.name
                # (e.g. 'SB ') do not always match exactly.
                my $svc_site = $c->model('DBEncy')->resultset('Site')->search(
                    { -or => [ { name => $mod_site }, \[ 'LOWER(TRIM(name)) = ?', lc($mod_site) ] ] },
                    { rows => 1 }
                )->single;
                if ($svc_site) {
                    my @svc_grants = $c->model('DBEncy')->resultset('MembershipServiceAccess')->search({
                        user_id   => $c->session->{user_id},
                        site_id   => $svc_site->id,
                        is_active => 1,
                    })->all;
                    for my $sg (@svc_grants) {
                        next if $sg->is_expired;
                        my $k = _module_key($sg->service_name);
                        $enabled{$k} = 1 if length $k;
                    }
                }
            }
            # Keep alias pairs in sync so templates can use either key.
            for my $pair (['3d', 'printing_3d'], ['workshop', 'workshops'], ['beekeeping', 'apiary']) {
                my ($x, $y) = @$pair;
                if ($enabled{$x} || $enabled{$y}) { $enabled{$x} = $enabled{$y} = 1 }
            }
            $c->stash->{enabled_modules} = \%enabled;
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto',
                "enabled_modules load failed (table may not exist yet): $@");
            $c->stash->{enabled_modules} = {};
        }

        # Planning access — shared by TopDropListPlanning, Brew nav, login menu, etc.
        my $can_plan = 0;
        if ($c->session->{username}) {
            my $user_roles = $c->stash->{user_roles} || [];
            my %guest_role = map { $_ => 1 } qw(guest anonymous Guest Anonymous);
            my $is_guest = ref($user_roles) eq 'ARRAY'
                ? (grep { $guest_role{$_} } @$user_roles) ? 1 : 0
                : 0;
            unless ($is_guest) {
                $can_plan = 1;
                my $em = $c->stash->{enabled_modules};
                if (ref($em) eq 'HASH' && exists $em->{planning} && !$em->{planning}) {
                    $can_plan = 0;
                }
            }
        }
        $c->stash->{can_plan} = $can_plan;

        # Planning menu (CSC-20260909-2862): developers, editors and admins on
        # every site; other users only when planning is in enabled_modules.
        # session->{roles} is an arrayref (normalized above from a comma list).
        my $pr = $c->stash->{user_roles} || [];
        $pr = [ split /\s*,\s*/, $pr ] unless ref $pr eq 'ARRAY';
        my $planning_staff = $c->stash->{is_admin}
            || (grep { my $r = lc($_ // ''); $r =~ s/^\s+|\s+$//g; $r =~ /^(developer|editor|admin)$/ } @$pr);
        $c->stash->{planning_staff} = $planning_staff ? 1 : 0;

        # Beekeeping nav — site addon (hosting/site_modules), BMaster site, or per-user grant.
        # Admin role alone does not enable the menu (unlike the old TopDropListBeekeeping bypass).
        my $can_beekeep = 0;
        my $bee_site    = $c->stash->{SiteName} || $c->session->{SiteName} || '';
        my $em_bee      = $c->stash->{enabled_modules};
        $em_bee = {} unless ref($em_bee) eq 'HASH';
        if ($bee_site eq 'BMaster') {
            $can_beekeep = 1;
        }
        elsif ($em_bee->{beekeeping} || $em_bee->{apiary}) {
            $can_beekeep = 1;
        }
        $c->stash->{can_beekeep} = $can_beekeep;

        # Check if current site has active priced inventory items (for Shop nav visibility)
        eval {
            my $shop_site = $c->stash->{SiteName} || $c->session->{SiteName} || 'none';
            # Site-wide + static-ish: cache per-worker with the module TTL so this
            # COUNT doesn't run on every request (multiplies under DB latency).
            my $now_shop = time();
            my $sc = $_shop_flag_cache{$shop_site};
            if ($sc && ($now_shop - $sc->{at}) < $_SITE_MODULES_TTL) {
                $c->stash->{site_has_shop} = $sc->{val};
            } else {
                my $shop_count = $c->model('DBEncy')->resultset('Accounting::InventoryItem')->search({
                    sitename     => $shop_site,
                    status       => 'active',
                    show_in_shop => 1,
                }, { rows => 1 })->count;
                my $val = $shop_count ? 1 : 0;
                $_shop_flag_cache{$shop_site} = { val => $val, at => $now_shop };
                $c->stash->{site_has_shop} = $val;
            }
        };
        if ($@) {
            $c->stash->{site_has_shop} = 0;
        }

        # CRITICAL: Debug Bar Implementation - DO NOT REMOVE
        # This section provides server information for the debug bar UI
        # which displays hostname, IP, and database connection info to admins/debug mode.
        # Removing this breaks admin diagnostic capability and page rendering visibility.
        
        # Get server information - extract from database connection if available
        my $db_host = 'Unknown';
        my $system_info = Comserv::Util::SystemInfo::get_system_info();
        
        # Get application directory name to distinguish between workflows
        my $app_workflow = Comserv::Util::SystemInfo->get_app_workflow($c->config->{home});
        $c->stash->{app_workflow} = $app_workflow;

        # Expose the friendly system identifier (workstation / production) to all templates
        $c->stash->{system_identifier} = Comserv::Util::Logging->get_system_identifier();

        # AI model guard banner for admin/developer — shows on every page when the
        # user should switch away from a paid model.  Two triggers:
        #   1. SuperGrok daily cap reached (fast file read)
        #   2. OpenRouter spend exceeds soft caps (cached 60 s, DB read on miss)
        {
            my $guard_roles = [ 'admin', 'developer' ];
            my $user_roles  = $c->session->{roles} || [];
            $user_roles = [ split /,/, $user_roles ] unless ref $user_roles eq 'ARRAY';
            if (grep { my $r = $_; grep { /^$r$/i } @$guard_roles } @$user_roles) {
                my $locked = 0;
                my $notice = '';
                # --- SuperGrok guard (fast file read) ---
                my $guard_file = $c->config->{home}
                    . '/root/static/ai/supergrok_guard.json';
                if (-f $guard_file) {
                    my $g = eval {
                        open my $fh, '<:raw', $guard_file or die;
                        local $/; my $raw = <$fh>; close $fh;
                        JSON::decode_json($raw);
                    };
                    if ($g && $g->{off_today}) {
                        $locked = 1;
                        $notice = sprintf(
                            'Super Grok capped — coding on %s/%s until %s',
                            $g->{switch_provider} || 'openrouter',
                            $g->{switch_model}  || 'unknown',
                            $g->{reset_at}      || 'next reset');
                    }
                }
                # --- OpenRouter spend caps (cached 60 s by Router) ---
                if (!$locked) {
                    my $sp = eval {
                        require Comserv::Model::AI2::Router;
                        Comserv::Model::AI2::Router->new->openrouter_spend($c);
                    };
                    if ($sp && $sp->{ok}) {
                        my @caps;
                        # Oct 30 2026: caps from the ONE shared file (~/.comserv/ai_caps.json), repo json fallback, never hard-coded.
                        require Comserv::Util::AI::ModelChains;
                        my $cap = Comserv::Util::AI::ModelChains->channel_caps(
                            scalar eval { Comserv::Util::AI::ModelChains->load($c) }, 'openrouter',
                            logger => sub { $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'auto', $_[1]) });
                        for my $w (qw(day week month)) {
                            push @caps, sprintf('%s $%.2f/$%.2f', $w, $sp->{$w} || 0, $cap->{$w})
                                if ($sp->{$w} || 0) >= $cap->{$w};
                        }
                        if (@caps) {
                            $locked = 1;
                            $notice = 'OpenRouter spend cap reached — '
                                . join(' · ', @caps)
                                . ' — switch to free models';
                        }
                    }
                }
                $c->stash->{supergrok_guard_locked} = $locked;
                $c->stash->{supergrok_guard_notice} = $notice if $notice;
            }
        }

        # Read build version baked into the image (or generated by deploy)
        my $version_file = $c->config->{home} . '/version.json';
        if (-f $version_file) {
            my $app_version = eval {
                open my $vf, '<', $version_file or die;
                local $/; my $json = <$vf>; close $vf;
                JSON::decode_json($json);
            };
            $c->stash->{app_version} = $app_version if $app_version && ref $app_version eq 'HASH';
            # Footer shows the build time in Pacific (PDT/PST), not UTC.
            if ($c->stash->{app_version} && ($c->stash->{app_version}{build_date} // '') =~ /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)Z$/) {
                require POSIX; require Time::Local;
                my $ep = eval { Time::Local::timegm($6, $5, $4, $3, $2 - 1, $1) };
                if (defined $ep) {
                    { local $ENV{TZ} = 'America/Vancouver'; POSIX::tzset();
                      $c->stash->{app_version}{build_date_local} = POSIX::strftime('%Y-%m-%d %H:%M %Z', localtime $ep); }
                    POSIX::tzset();
                }
            }
            # version.json is a build stamp (always "main" on a baked image).
            # Worktree servers must show the live checkout, not the bake label.
            if (IS_DEV_WORKTREE && $c->stash->{app_version} && $c->stash->{app_workflow}
                    && $c->stash->{app_workflow} ne 'main') {
                $c->stash->{app_version}{branch} = $c->stash->{app_workflow};
            }
        }

        # Overlay the LIVE branch/commit onto the build-time stamp so the global
        # header always reflects the checkout the app is actually running from
        # (e.g. a git-dev worktree serving on 4004 must not report "main" from an
        # out-of-date version.json and trick a developer into committing to main).
        # build_date / build_host keep their baked values; only branch + commit
        # are corrected. The "+local" suffix is preserved when the live short sha
        # differs from the baked one (or absent) so the "locally modified" signal
        # survives the overlay.
        #
        # SECURITY / NOISE: only run live git for staff who can see the debug bar
        # (admin or debug_mode). Public pages (marketplace, bots, crawlers) must
        # NEVER spawn `git branch --show-current` — that is not "bots accessing
        # /admin/git"; it was a side effect of Root::auto on every request, which
        # also flooded error-audit when prod images have no usable checkout.
        # The Git: branch@sha line in pagetop.tt is already IF is_admin||debug.
        if ($c->stash->{app_version}
            && ($c->stash->{is_admin} || ($c->session->{debug_mode} // 0) == 1)
        ) {
            # Skip the live-git overlay when this tree has no .git (prod image).
            # App home is Comserv/; the git root is usually one level up.
            # Worktrees use a .git *file*. Without this guard every request
            # spawned `git branch --show-current` → exit 128 → ERROR audit todo.
            my $app_home = $c->config->{home} || '';
            my $has_git  = $app_home && (
                -e "$app_home/.git" || -e "$app_home/../.git"
            );
            my $live = ($has_git) ? eval {
                Comserv::Util::Git->new(logging => $self->logging)
                    ->current_branch_and_commit($c);
            } : undef;
            if ($live && $live->{branch}) {
                my $av   = $c->stash->{app_version};
                my $baked = $av->{commit} // '';
                $baked =~ s/\+local$//;
                my $suffix = ($live->{commit} ne $baked) ? '+local' : '';
                $av->{branch} = $live->{branch};
                $av->{commit} = $live->{commit} . $suffix;
            }
        }
        
        # Validate system_info returned valid data, add defaults if needed
        if (!$system_info || !ref($system_info)) {
            $system_info = {
                hostname => 'Unknown',
                ip => 'Unknown',
                os => $^O,
                perl_version => $^V,
            };
        }
        
        # CRITICAL: Ensure system_info values are never empty strings - treat empty as Unknown
        $system_info->{hostname} = 'Unknown' if !$system_info->{hostname} || $system_info->{hostname} eq '';
        $system_info->{ip} = 'Unknown' if !$system_info->{ip} || $system_info->{ip} eq '';
        
        # Populate database connections information for debug display.
        # This is STATIC config (DBEncy / DBForager connect_info) that never
        # changes per request — yet it used to be re-read and re-logged on every
        # single request, which under a client polling storm is enough to peg the
        # CPU. Cache it per worker, refreshed every 5 minutes, following the same
        # precedent as $_remotedb_status. Safe on a multi-domain production host
        # because the DB topology is identical for every domain this process serves.
        my @db_connections;
        my $now = time();
        if (defined $_db_connections_cache
            && ($now - $_db_connections_checked) <= $_DB_CONN_TTL) {
            # Cache hit: reuse the frozen host + connection list, no model/DB work.
            $db_host = $_db_connections_cache->[0];
            @db_connections = @{ $_db_connections_cache->[1] };
        } else {
        my @db_connections_live;
        eval {
            # Try to get database connection info from active models
            if ($c->model('DBEncy')) {
                eval {
                    my $conn_info = $c->model('DBEncy')->get_connection_info();
                    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                        "DBEncy connection info: " . (defined $conn_info ? (ref $conn_info ? "hash ref" : "scalar: $conn_info") : "undef"));
                        
                    if ($conn_info && ref($conn_info) eq 'HASH') {
                        my $dsn = $conn_info->{current_dsn};
                        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                            "DBEncy DSN: $dsn");
                        
                        # Extract host from DSN: DBI:mysql:database=xyz;host=192.168.1.198;port=3306
                        # or dbi:MariaDB:database=ency;host=192.168.1.198;port=3306
                        my $host = 'Unknown';
                        if ($dsn && $dsn ne '' && $dsn ne 'Unknown') {
                            if ($dsn =~ /host=([^;]+)/) {
                                $host = $1;
                                # Clean up host value
                                $host =~ s/^\s+|\s+$//g;  # Trim whitespace
                                $db_host = $host if $db_host eq 'Unknown' && $host ne 'Unknown';  # Use first available host
                                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                                    "DBEncy host extracted: $host");
                            } else {
                                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                                    "DBEncy DSN has no host= pattern (likely SQLite): $dsn");
                            }
                        }
                        
                        push @db_connections_live, {
                            type => 'DBEncy',
                            name => 'Ency',
                            ip => $host
                        };
                        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                            "Added DBEncy to db_connections with host: $host");
                    } else {
                        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto', 
                            "DBEncy connection info is not a valid hash ref");
                    }
                };
                if ($@) {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto', 
                        "Error extracting DBEncy connection info: $@");
                }
            } else {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto', 
                    "DBEncy model not available");
            }
            
            if ($c->model('DBForager')) {
                eval {
                    my $conn_info = $c->model('DBForager')->get_connection_info();
                    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                        "DBForager connection info: " . (defined $conn_info ? (ref $conn_info ? "hash ref" : "scalar: $conn_info") : "undef"));
                        
                    if ($conn_info && ref($conn_info) eq 'HASH') {
                        my $dsn = $conn_info->{current_dsn};
                        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                            "DBForager DSN: $dsn");
                        
                        # Extract host from DSN
                        my $host = 'Unknown';
                        if ($dsn && $dsn ne '' && $dsn ne 'Unknown') {
                            if ($dsn =~ /host=([^;]+)/) {
                                $host = $1;
                                # Clean up host value
                                $host =~ s/^\s+|\s+$//g;  # Trim whitespace
                                $db_host = $host if $db_host eq 'Unknown' && $host ne 'Unknown';  # Use first available host
                                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                                    "DBForager host extracted: $host");
                            } else {
                                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                                    "DBForager DSN has no host= pattern (likely SQLite): $dsn");
                            }
                        }
                        
                        push @db_connections_live, {
                            type => 'DBForager',
                            name => 'Forager',
                            ip => $host
                        };
                        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto', 
                            "Added DBForager to db_connections with host: $host");
                    } else {
                        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto', 
                            "DBForager connection info is not a valid hash ref");
                    }
                };
                if ($@) {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto', 
                        "Error extracting DBForager connection info: $@");
                }
            } else {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto', 
                    "DBForager model not available");
            }
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto', 
                "Error in database connection extraction: $@");
        }
        # Freeze the resolved host + connection list for the next requests.
        # Guard against a totally empty result so a transient failure doesn't
        # wedge the cache (we simply skip caching and retry next request).
        if (@db_connections_live || $db_host ne 'Unknown') {
            $_db_connections_cache   = [ $db_host, \@db_connections_live ];
            $_db_connections_checked = $now;
        }
        @db_connections = @db_connections_live;
        } # end cache-aware gather

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto', 
            "Database connections collected: " . scalar(@db_connections) . " entries");
        
        # CRITICAL FALLBACK: If no database connections were added from models,
        # add a placeholder entry to ensure debug bar shows database info
        if (scalar(@db_connections) == 0) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto', 
                "No database connections collected from models - adding fallback entries");
            
            # Add placeholder entries so the debug bar displays SOMETHING
            push @db_connections, {
                type => 'DBEncy',
                name => 'Ency (fallback)',
                ip => 'Not available'
            };
            push @db_connections, {
                type => 'DBForager',
                name => 'Forager (fallback)',
                ip => 'Not available'
            };
        }
        
        # FALLBACK: If no host extracted from models (they may have fallen back to SQLite),
        # try to read db_config.json directly to get the configured primary database host
        if ($db_host eq 'Unknown') {
            eval {
                require JSON;
                my $config_paths = [
                    '/opt/comserv/db_config.json',  # Docker/production path
                    $ENV{COMSERV_DB_CONFIG},  # Environment variable override
                    (exists $ENV{CATALYST_ROOT}) ? ($ENV{CATALYST_ROOT} . '/../db_config.json') : (),
                ];
                
                foreach my $config_path (@$config_paths) {
                    next unless $config_path && -f $config_path;
                    
                    eval {
                        local $/;
                        open my $fh, '<', $config_path or die "Cannot open $config_path: $!";
                        my $json_text = <$fh>;
                        close $fh;
                        
                        my $config = JSON::decode_json($json_text);
                        
                        # Get the first non-placeholder production connection (highest priority)
                        foreach my $conn_name (sort {
                            ($config->{$a}{priority} // 999) <=> ($config->{$b}{priority} // 999)
                        } keys %$config) {
                            my $conn = $config->{$conn_name};
                            next unless ref($conn) eq 'HASH';
                            next if $conn->{db_type} && $conn->{db_type} eq 'sqlite';  # Skip SQLite
                            next unless $conn->{host};
                            next if $conn->{host} =~ /YOUR_|PLACEHOLDER|localhost/i;  # Skip placeholders and localhost
                            
                            $db_host = $conn->{host};
                            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto',
                                "Extracted DB host from config: $db_host (from $conn_name)");
                            last;
                        }
                    };
                    last if $db_host ne 'Unknown';
                }
            };
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto',
                "DB config fallback: db_host = $db_host") if $db_host ne 'Unknown';
        }
        
        $c->stash->{db_connections} = \@db_connections;
        
        # Set active database environment
        eval {
            require Comserv::Util::DatabaseEnv;
            my $db_env = Comserv::Util::DatabaseEnv->new();
            my $active_env = $db_env->get_active_environment($c);
            $c->stash->{active_db_environment} = $active_env;
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto',
                "Error getting active database environment: $@");
            $c->stash->{active_db_environment} = 'production';
        }
        
        # CRITICAL DIAGNOSTICS: Log actual values before stash assignment
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto',
            "DEBUG: system_info->{hostname}='" . (defined $system_info->{hostname} ? $system_info->{hostname} : 'UNDEF') . "', " .
            "system_info->{ip}='" . (defined $system_info->{ip} ? $system_info->{ip} : 'UNDEF') . "', " .
            "db_host='$db_host'");
        
        # Set server_hostname to the Catalyst web server's IP (NOT the database host).
        # The database host is already shown separately in the Databases section.
        # system_info->{ip} returns the actual IP of the machine running Catalyst.
        my $display_hostname = ($system_info->{ip} && $system_info->{ip} ne 'Unknown')
            ? $system_info->{ip} : $system_info->{hostname};
        # Final safety check - ensure it's never empty or undef
        $display_hostname = 'Unknown' if !$display_hostname || $display_hostname eq '';
        
        # CRITICAL: Before setting stash, log the exact value being set
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto',
            "CRITICAL DEBUG: About to set server_hostname='$display_hostname' into stash");
        $c->stash->{server_hostname} = $display_hostname;
        
        # Verify stash was actually set
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto',
            "CRITICAL DEBUG: Verified stash server_hostname='" . $c->stash->{server_hostname} . "'");
        
        # Set server_ip to the actual server's network IP (Docker container IP for Catalyst)
        # CRITICAL: Always ensure a non-empty value to prevent blank display in templates
        my $display_ip = $system_info->{ip};
        # Final safety check - ensure it's never empty or undef
        $display_ip = 'Unknown' if !$display_ip || $display_ip eq '';
        
        # CRITICAL: Before setting stash, log the exact value being set
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto',
            "CRITICAL DEBUG: About to set server_ip='$display_ip' into stash");
        $c->stash->{server_ip} = $display_ip;

        # ── ACTIVE DB USER (for the on-page admin banner) ──────────────────
        # Show which MariaDB/MySQL user the app is actually connected as.
        # DBEncy::COMPONENT resolves this at startup; surface it for admins.
        my $db_user_info = eval { $c->model('DBEncy')->get_connection_info() } || {};
        my $active_db_user = $db_user_info->{current_username} || 'unknown';
        my $active_db_auth = $db_user_info->{startup_info}{auth_source} || 'unknown';
        $c->stash->{active_db_user}      = $active_db_user;
        $c->stash->{active_db_auth_source} = $active_db_auth;
        $c->stash->{active_db_host}      = $db_user_info->{startup_info}{host} || '';
        $c->stash->{active_db_name}      = $db_user_info->{startup_info}{database} || '';
        
        # Verify stash was actually set
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'auto',
            "CRITICAL DEBUG: Verified stash server_ip='" . $c->stash->{server_ip} . "'");
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto', 
            "Server info - DB Host: $db_host, Hostname: $display_hostname, IP: $display_ip");

        $self->_normalize_debug_msg($c);

        # ── CANONICAL AI MODEL CATALOG ────────────────────────────────────
        # SINGLE SOURCE OF TRUTH: Comserv::Util::ModelCatalog owns the list for
        # EVERY AI surface. Ordinary page loads use the cheap default cache
        # (built without probing Ollama). AI surfaces explicitly refresh once per
        # session when opened, so Ollama is only probed when the user asks for it.
        # Stash both shapes only when a controller has pre-populated them; the
        # default is empty so js_load.tt falls back to a lazy /ai2/providers fetch.
        unless (defined $c->stash->{ai_model_catalog}) {
            $c->stash->{ai_model_catalog}      = [];
            $c->stash->{ai_model_catalog_json} = '[]';
        }

        # Role + page context used by the .tt to SORT/order the dropdown.
        my $roles = $c->session->{roles} || [];
        $roles = [ split(/\s*,\s*/, $roles) ] unless ref $roles;
        $c->stash->{ai_is_priv} = Comserv::Util::ModelCatalog->can_select_model($c) ? 1 : 0;
        $c->stash->{ai_role_tier} = Comserv::Util::ModelCatalog->_role_tier($c);
        $c->stash->{ai_is_guest} = Comserv::Util::ModelCatalog->is_guest_tier($c) ? 1 : 0;
        $c->stash->{ai_can_select_model} = $c->stash->{ai_is_priv};
        my $ai_page = eval {
            my $r = $c->model('AI2::Router');
            $r && $r->can('infer_page') ? $r->infer_page($c->request->path) : 'chat';
        } || 'chat';
        $c->stash->{ai_chat_page} ||= $ai_page;
        # Pre-selected model. Guests/members get a FREE OpenRouter model (no cost,
        # and no load on the already-saturated workstation GPU); privileged users
        # on a coding surface get the pinned coding model. Without this the
        # browser just selects the first option alphabetically, which silently
        # sent every guest to a local Ollama model.
        $c->stash->{ai_default_model}
            = Comserv::Util::ModelCatalog->default_for($c, page => $ai_page);

        return 1; # Continue processing
    };

    # Error handling for auto() method
    if ($@) {
        my $error = $@;
        # $c->detach inside auto() is normal control flow, not an error; rethrow it.
        die $error if !ref($error) && $error =~ /^catalyst_detach/;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'auto', 
            "Exception in auto() method: $error");
        
        # Set HTTP 500 status
        $c->response->status(500);
        
        # Prepare error stash variables for error.tt template
        $c->stash->{error_title} = 'Application Initialization Error';
        $c->stash->{error_msg} = 'An error occurred while initializing the application.';
        $c->stash->{technical_details} = $error;
        $c->stash->{template} = 'error.tt';
        
        # Use detach() to cleanly exit and let default view rendering handle it
        # DO NOT use forward() as it can cause infinite loops with view processing
        $c->detach( $c->view('TT') );
        
        # Return 0 to halt further action processing after error
        return 0;
    }
    
    return 1;
}

sub health :Path('/health') :Args(0) {
    my ($self, $c) = @_;
    
    # Readiness check used by Docker HEALTHCHECK and HAProxy. No session, no
    # logging. 200 only when the real DB (MariaDB/MySQL, not the SQLite
    # fallback) answers and the core tables exist; otherwise 503 so HAProxy
    # stops routing here (Oct 31 2026: production1 served 500s from an empty
    # SQLite DB while /health said ok). Result cached per worker for
    # <DBReadiness> health_cache_s seconds (default 5), so it stays cheap.
    require Comserv::Util::DbReadiness;
    my $s   = Comserv::Util::DbReadiness->settings($c->config);
    my $dbh = eval { $c->model('DBEncy')->schema->storage->dbh };
    my $r   = Comserv::Util::DbReadiness->check($dbh,
        cache_s => $s->{health_cache_s}, tables => $s->{core_tables});
    $c->response->content_type('application/json');
    $c->response->header('Cache-Control' => 'no-store');
    if ($r->{ok}) {
        $c->response->status(200);
        $c->response->body('{"status":"ok","db":"ok"}');
    } else {
        (my $why = $r->{error} // 'db not ready') =~ s/["\\\x00-\x1f]/ /g;
        $c->response->status(503);
        $c->response->body(qq({"status":"unavailable","db":"$why"}));
    }
    $c->detach;
    return;
}

sub health_detail :Path('/health/detail') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json');

    my %info;
    my $ok = 1;

    # 1. Process info
    $info{pid}     = $$;
    $info{uptime}  = time() - $^T;

    # 2. Memory (Linux /proc/self/status)
    eval {
        open my $fh, '<', '/proc/self/status' or die;
        while (<$fh>) {
            if (/^VmRSS:\s+(\d+)\s+kB/) { $info{mem_rss_kb} = $1 + 0; last }
        }
        close $fh;
    };

    # 3. Starman sibling workers (how many Perl processes share same parent)
    eval {
        my $ppid = getppid();
        my @siblings = split /\n/, `ps --no-headers -o pid --ppid $ppid 2>/dev/null` // '';
        $info{worker_siblings} = scalar(grep { /\d/ } @siblings);
    };

    # 4. Session dir writable
    eval {
        my $sess_dir = $ENV{COMSERV_SESSION_DIR} || '/tmp/comserv/session';
        $info{session_dir_ok} = (-d $sess_dir && -w $sess_dir) ? 1 : 0;
        my $using_dbic = ($c->config->{'Plugin::Session'} && $c->config->{'Plugin::Session'}{dbic_class}) ? 1 : 0;
        if (!$info{session_dir_ok} && !$using_dbic) {
            $ok = 0;
        }
    };

    # 5. Quick DB ping (non-blocking, 2s timeout)
    eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm(2);
        my $schema = $c->model('DBEncy');
        $schema->storage->dbh->ping;
        alarm(0);
        $info{db_ok} = 1;
    };
    if ($@) {
        alarm(0);
        $info{db_ok}    = 0;
        $info{db_error} = "$@";
        $ok = 0;
    }

    my $status = $ok ? 'ok' : 'degraded';
    $info{status} = $status;

    # Log to system_log if degraded so admin/logging shows the reason
    if (!$ok) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'health_detail',
            "[HEALTH_DETAIL] status=$status db_ok=" . ($info{db_ok}//0) .
            " mem_rss_kb=" . ($info{mem_rss_kb}//'?') .
            " workers=" . ($info{worker_siblings}//'?') .
            " session_ok=" . ($info{session_dir_ok}//'?') .
            " db_error=" . ($info{db_error}//'none'));
    }

    require JSON;
    $c->response->status($ok ? 200 : 503);
    $c->response->body(JSON::encode_json(\%info));
    $c->detach;
    return;
}

sub index :Path('/') :Args(0) {
    my ($self, $c) = @_;

    # LAYER 2: Index Action Protection - wrap entire action in error handling
    eval {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', "Starting index action. User exists: " . ($self->user_exists($c) ? 'Yes' : 'No'));
        $c->stash->{forwarder} = '/'; # Set a default forward path

        # Log if there's a view parameter, but don't handle specific views here
        if ($c->req->param('view')) {
            my $view = $c->req->param('view');
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', "View parameter detected: $view");
        }

        # Brew sitename or brew.* host → brewing dashboard as site home (/)
        my $brew_home = 0;
        eval {
            my $em = $c->stash->{enabled_modules};
            $em = {} unless ref($em) eq 'HASH';
            my $site_lc = lc( $c->stash->{SiteName} || $c->session->{SiteName} || '' );
            my $host = $c->req->uri->host || '';
            $host =~ s/^www\.//i;
            # em->{brew} alone must NOT steal / for other sitenames (e.g. 3d).
            if ( $site_lc eq 'brew' || $host =~ /^brew\./i ) {
                $brew_home = 1;
            }
        };
        if ($brew_home) {
            my $brew_ctrl = eval { $c->controller('Brew') };
            if ($brew_ctrl) {
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index',
                    'Forwarding / to Brew addon home');
                eval { $c->forward( $brew_ctrl->action_for('index') ) };
                return 1 unless $@;
            }
            $c->response->redirect( $c->uri_for('/brew') );
            return;
        }

        # Get ControllerName from the session
        my $ControllerName = $c->session->{ControllerName} || undef; # Default to undef if not set
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', "Fetched ControllerName from session: " . ($ControllerName // 'undefined'));

        if ($ControllerName && $ControllerName ne 'Root') {
            # Check if the controller exists before attempting to detach
            my $controller_exists = 0;
            eval {
                # Try to get the controller object
                my $controller = $c->controller($ControllerName);
                $controller_exists = 1 if $controller;
            };

            if ($controller_exists) {
                # Forward to the controller's index action
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', "Forwarding to $ControllerName controller's index action");

                eval { $c->forward($c->controller($ControllerName)->action_for('index')) };
                return 1 unless $@;
            } else {
                # Log the error and fall back to Root's index template
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'index',
                    "Controller '$ControllerName' not found or not loaded. Falling back to Root's index template.");

                # Set a flash message for debugging
                $c->flash->{error_msg} = "Controller '$ControllerName' not found. Please try again or contact the administrator.";

                # Default to Root's index template - let default view rendering handle it
                $c->stash(template => 'index.tt');
                return 1;
            }
        } else {
            # Default to Root's index template - let default view rendering handle it
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', "Defaulting to Root's index template");
            $c->stash(template => 'index.tt');
            return 1;
        }

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', "Completed index action");
        return 1; # Allow the request to proceed
    };
    
    # Error handling for index() method
    if ($@) {
        my $error = $@;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'index', 
            "Exception in index() action: $error");
        
        # Set HTTP 500 status
        $c->response->status(500);
        
        # Prepare error stash variables for error.tt template
        $c->stash->{error_title} = 'Home Page Error';
        $c->stash->{error_msg} = 'An error occurred while loading the home page.';
        $c->stash->{technical_details} = $error;
        $c->stash->{template} = 'error.tt';
        
        # Use detach() to cleanly exit and let default view rendering handle it
        # DO NOT use forward() as it can cause infinite loops with view processing
        $c->detach( $c->view('TT') );
        
        return 0; # Halt further processing
    }
}


sub set_theme {
    my ($self, $c) = @_;

    # Get the site name
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'set_theme', "Setting theme for site: $site_name");

    # Get all available themes from canonical ThemeConfig
    my $all_themes = $c->model('ThemeConfig')->get_all_themes($c);
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'set_theme',
        "Available themes: " . join(", ", sort keys %$all_themes));

    # Get the theme for this site from our theme config
    my $theme_name = $c->model('ThemeConfig')->get_site_theme($c, $site_name);

    # Make sure the theme exists
    if (!exists $all_themes->{$theme_name}) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'set_theme',
            "Theme '$theme_name' not found in available themes, defaulting to 'default'");
        $theme_name = 'default';
    }

    # Add the theme name to the stash
    $c->stash->{theme_name} = $theme_name;

    # Add all available themes to the stash
    $c->stash->{available_themes} = [sort keys %$all_themes];

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'set_theme',
        "Set theme for site $site_name to $theme_name");
}

# A shared dev host maps to CSC and must not override a login's own site.
# A public domain that maps to a site is specific: that site wins.
# One list. CodingAccess / DevPreview / ClientIP classify a different question
# (who may code, whether this process is the workstation, client IP).
sub _is_shared_host {
    my ($host) = @_;
    return 1 unless defined $host && length $host;
    $host = lc $host;
    $host =~ s/:\d+\z//;
    $host =~ s/^\[|\]$//g;
    return 1 if $host eq 'localhost' || $host eq '127.0.0.1' || $host eq '::1';
    return 1 if $host =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
    return 1 if $host =~ /:/ && $host =~ /^[0-9a-f:]+$/;
    return 1 if $host =~ /\.(?:local|zero)$/;
    return 1 if $host =~ /^workstation/;
    return 1 if $host eq 'dev.computersystemconsulting.ca';
    return 0;
}

sub fetch_and_set {
    my ($self, $c, $param) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "Starting fetch_and_set action");

    my $value = $c->req->query_parameters->{$param};

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "Checking query parameter '$param'");

    # Validate a candidate SiteName against the site table before trusting it.
    # Hostnames (e.g. 'workstation'), bot garbage or typos must NOT be written
    # into stash/session — an unresolved SiteName poisons the session and makes
    # every later site_setup fail (see error-audit todo 2243).
    my $_validate_site = sub {
        my ($name) = @_;
        return 0 unless defined $name && length $name;
        my $s = eval { $c->model('Site')->get_site_details_by_name($c, $name) };
        return defined $s ? 1 : 0;
    };

    if (defined $value) {
        if ($_validate_site->($value)) {
            $c->stash->{SiteName} = $value;
            $c->session->{SiteName} = $value;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "Query parameter '$param' found: $value");
        } else {
            # Reject unresolvable value; leave SiteName unset so domain/default
            # resolution below still runs. Do not persist to session.
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'fetch_and_set',
                "Query parameter '$param' value '$value' does not resolve to a site - ignoring (falling through)");
            $value = undef;
        }
    } elsif (my $hdr_site = $c->req->header('X-Sitename')) {
        $hdr_site =~ s/[^a-zA-Z0-9._-]//g;
        if ($hdr_site) {
            if ($_validate_site->($hdr_site)) {
                $value = $hdr_site;
                $c->stash->{SiteName} = $value;
                $c->session->{SiteName} = $value;
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "X-Sitename header found: $value");
            } else {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'fetch_and_set',
                    "X-Sitename header '$hdr_site' does not resolve to a site - ignoring (falling through)");
                $value = undef;
            }
        }
    }

    # Host site is decided before the session lock. A specific public domain
    # (mapped, and not a shared dev host) wins over site_locked and over an
    # admin session. An explicit ?SiteName= / X-Sitename already in the stash
    # still wins. Shared or unmapped hosts keep the lock, the heal, and
    # /switch_site.
    my $req_host = eval { $c->req->uri->host };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'fetch_and_set',
            "Host read failed: $@");
        $req_host = '';
    }
    $req_host = '' unless defined $req_host;
    my $host_specific = 0;
    if (!_is_shared_host($req_host)) {
        my $mapped = eval { $c->model('Site')->get_site_domain($c, $req_host) };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'fetch_and_set',
                "Host site lookup failed for '$req_host': $@");
        } elsif ($mapped) {
            $host_specific = 1;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set',
                "Host '$req_host' is specific; session lock will not override it");
        }
    }

    # Sessions created before the login-site lock was added carry the host's
    # SiteName (CSC on dev) and no site_locked flag. Correct them once, in place,
    # so nobody has to log out to pick the fix up. Not on a specific public host.
    if (!$host_specific && defined $c->session->{user_id} && $c->session->{user_id} ne '' && !$c->session->{site_locked}) {
        eval {
            my $dbh = $c->model('DBEncy')->storage->dbh;
            my ($own) = $dbh->selectrow_array(
                "SELECT s.name FROM sites s JOIN user_site_roles usr ON usr.site_id = s.id
                  WHERE usr.user_id = ? AND LOWER(s.name) = LOWER(?)
                    AND (usr.is_active IS NULL OR usr.is_active = 1) LIMIT 1",
                undef, $c->session->{user_id}, $c->session->{username} // ''
            );
            $c->session->{site_locked} = 1;
            if ($own) {
                my $prev = $c->session->{SiteName} // '';
                $c->session->{SiteName} = $own;
                $c->stash->{SiteName}   = $own;
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set',
                    "Existing session healed: site '$prev' -> '$own' for user '"
                    . ($c->session->{username} // '?') . "'");
            }
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'fetch_and_set',
                "Session site heal failed: $@");
        }
    }

    # A SiteName already locked into the session (set at login, or by
    # /switch_site) survives every later request. Without this the hostname
    # default re-resolves each time and overwrites the login's site — which is
    # why a Shanta login on dev.computersystemconsulting.ca kept getting CSC.
    if (!$host_specific && !defined $c->stash->{SiteName} && defined $c->session->{SiteName} && length $c->session->{SiteName}) {
        my $sess_site = $c->session->{SiteName};
        my $uid       = $c->session->{user_id};
        my $allowed   = 0;
        if ($sess_site ne 'none' && $_validate_site->($sess_site)) {
            if ($c->session->{is_csc_admin}) {
                # switch_site is gated on this flag, not on a user_site_roles row.
                # Requiring a role here writes the hostname site back on the next request.
                $allowed = 1;
            } elsif (!defined $uid || $uid eq '') {
                $allowed = 1;    # anonymous: session site came from the host anyway
            } else {
                $allowed = eval {
                    my $dbh = $c->model('DBEncy')->storage->dbh;
                    $dbh->selectrow_array(
                        "SELECT 1 FROM user_site_roles usr JOIN sites s ON s.id = usr.site_id
                          WHERE usr.user_id = ? AND LOWER(s.name) = LOWER(?) LIMIT 1",
                        undef, $uid, $sess_site
                    ) || 0;
                } || 0;
            }
        }
        if ($allowed) {
            $c->stash->{SiteName} = $sess_site;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set',
                "Session SiteName '$sess_site' kept (locked at login) — host default skipped");
        }
    }

    if (!defined $c->stash->{SiteName}) {
        my $domain = $c->req->uri->host;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "Extracted domain: $domain");

        my $site_domain = $c->model('Site')->get_site_domain($c, $domain);
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "Site domain retrieved: " . ($site_domain ? Dumper({ $site_domain->get_columns }) : 'undef'));

        if ($site_domain) {
            my $site_id = $site_domain->site_id;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "Site ID: $site_id");

            my $site = $c->model('Site')->get_site_details($c, $site_id);
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "Site details retrieved: " . ($site ? Dumper({ $site->get_columns }) : 'undef'));

            if ($site) {
                $value = $site->name;
                $c->stash->{SiteName} = $value;
                $c->session->{SiteName} = $value;
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "SiteName set to: $value");

                my $home_view = $site->home_view;
                $home_view = 'SiteHome' if !defined $home_view || $home_view eq '';
                my $controller_exists = 0;
                eval {
                    my $ctrl = $c->controller($home_view);
                    $controller_exists = 1 if $ctrl;
                };

                if ($controller_exists) {
                    $c->stash->{ControllerName} = $home_view;
                    $c->session->{ControllerName} = $home_view;
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set', "ControllerName set to: $home_view");
                } else {
                    $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'fetch_and_set',
                        "Controller '$home_view' not found. Falling back to 'Root'.");
                    $c->stash->{ControllerName} = 'Root';
                    $c->session->{ControllerName} = 'Root';
                }
            }
        } else {
            # Domain not found in SiteDomain, try default site
            my $default_site = $c->model('Site')->get_default_site($c);
            if ($default_site) {
                $value = $default_site->name;
                $c->stash->{SiteName} = $value;
                $c->session->{SiteName} = $value;
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set',
                    "Domain not in DB; using default site: " . $value);
            } elsif (defined $c->session->{SiteName}) {
                $c->stash->{SiteName} = $c->session->{SiteName};
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set',
                    "Domain not in DB and no default site; using session SiteName: " . $c->session->{SiteName});
            } else {
                $c->session->{SiteName} = 'none';
                $c->stash->{SiteName} = 'none';
                $c->session->{ControllerName} = 'Root';
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'fetch_and_set',
                    "No site domain found and no default site; defaulting SiteName to 'none'");
            }
        }
    }

    return $value;
}

=head2 switch_site

CSC-admin persistent site switcher. GET /switch_site/<SiteName> re-scopes the
admin's active session to <SiteName> (sets $c->session->{SiteName}) and redirects
back to the referring page. This is the durable equivalent of the per-request
?SiteName= param: the whole app re-scopes to the chosen site until switched again.

Gated by the durable session flag is_csc_admin (captured at login), NOT
AdminAuth->is_csc_admin — the latter returns false once the active SiteName is no
longer 'CSC', which would lock a switched admin out of switching back.

=cut

sub switch_site :Path('/switch_site') :Args(1) {
    my ($self, $c, $target) = @_;

    # Gate: only a CSC/system admin (durable flag) may switch active site.
    unless ($c->session->{is_csc_admin}) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'switch_site',
            "Non-CSC-admin attempted site switch to '$target' (blocked)");
        $c->response->redirect($c->req->referer || $c->uri_for('/admin'));
        return;
    }

    $target = '' unless defined $target;
    $target =~ s/^\s+|\s+$//g;
    $target =~ s/[^a-zA-Z0-9._-]//g;   # sanitise — site names are simple identifiers

    if ($target eq '') {
        $c->response->redirect($c->req->referer || $c->uri_for('/admin'));
        return;
    }

    # Validate the target actually exists as a Site.
    my $site = eval { $c->model('Site')->get_site_details_by_name($c, $target) };
    if (!$site) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'switch_site',
            "Site switch requested for unknown site '$target' (ignored)");
        $c->response->redirect($c->req->referer || $c->uri_for('/admin'));
        return;
    }

    # Persist the new active site for the session (mirrors fetch_and_set's write).
    $c->session->{SiteName} = $target;
    $c->stash->{SiteName}   = $target;
    $c->session->{site_locked} = 1;    # an explicit switch is a decision, keep it

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'switch_site',
        "CSC admin switched active site to '$target'");

    # Redirect back to where they were so the page reloads re-scoped.
    $c->response->redirect($c->req->referer || $c->uri_for('/admin'));
}

sub track_application_start {
    my ($self, $c) = @_;

    # Only track once per application start
    return if $self->_application_start_tracked;
    $self->_application_start_tracked(1);

    # Get the current date
    my $current_date = DateTime->now->ymd; # Format: YYYY-MM-DD

    # Path to the JSON file
    my $json_file = $c->path_to('root', 'Documentation', 'completed_items.json');

    # Check if the file exists
    if (-e $json_file) {
        # Read the JSON file
        open my $fh, '<:encoding(UTF-8)', $json_file or do {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'track_application_start', "Cannot open $json_file for reading: $!");
            return;
        };
        my $json_content = do { local $/; <$fh> };
        close $fh;

        # Parse the JSON content
        my $data;
        eval {
            $data = decode_json($json_content);
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'track_application_start', "Error parsing JSON: $@");
            return;
        }

        # Check if we already have any application start entry
        my $entry_exists = 0;
        my $latest_start_date = '';

        foreach my $item (@{$data->{completed_items}}) {
            if ($item->{item} =~ /^Application started/) {
                # Keep track of the latest application start date
                if ($item->{date_created} gt $latest_start_date) {
                    $latest_start_date = $item->{date_created};
                }

                # If we already have an entry for today, mark it as existing
                if ($item->{date_created} eq $current_date) {
                    $entry_exists = 1;
                }
            }
        }

        # If we have a previous application start entry but not for today,
        # update that entry instead of creating a new one
        if (!$entry_exists && $latest_start_date ne '') {
            for my $i (0 .. $#{$data->{completed_items}}) {
                my $item = $data->{completed_items}[$i];
                if ($item->{item} =~ /^Application started/ && $item->{date_created} eq $latest_start_date) {
                    # Update the existing entry with today's date
                    $data->{completed_items}[$i]->{item} = "Application started on $current_date";
                    $data->{completed_items}[$i]->{date_created} = $current_date;
                    $data->{completed_items}[$i]->{date_completed} = $current_date;
                    $entry_exists = 1; # Mark as existing so we don't create a new one

                    # Write the updated data back to the file
                    open my $fh, '>:encoding(UTF-8)', $json_file or do {
                        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'track_application_start', "Cannot open $json_file for writing: $!");
                        return;
                    };

                    eval {
                        print $fh encode_json($data);
                    };
                    if ($@) {
                        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'track_application_start', "Error encoding JSON: $@");
                        close $fh;
                        return;
                    }

                    close $fh;
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'track_application_start', "Updated application start entry to $current_date");
                    last;
                }
            }
        }

        # If no entry exists for today, add one
        if (!$entry_exists) {
            # Create a new entry
            my $new_entry = {
                item => "Application started on $current_date",
                status => "completed",
                date_created => $current_date,
                date_completed => $current_date,
                commit => "system" # Indicate this is a system-generated entry
            };

            # Add the new entry to the data
            push @{$data->{completed_items}}, $new_entry;

            # Write the updated data back to the file
            open my $fh, '>:encoding(UTF-8)', $json_file or do {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'track_application_start', "Cannot open $json_file for writing: $!");
                return;
            };

            eval {
                print $fh encode_json($data);
            };
            if ($@) {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'track_application_start', "Error encoding JSON: $@");
                close $fh;
                return;
            }

            close $fh;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'track_application_start', "Added application start entry for $current_date");
        } else {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'track_application_start', "Application start entry for $current_date already exists");
        }
    } else {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'track_application_start', "JSON file $json_file does not exist");
    }
    
    # Temporarily add back the uri_no_port function to prevent template errors
    # This will be removed once all templates are updated
    $c->stash->{uri_no_port} = sub {
        my $path = shift;
        my $uri = $c->uri_for($path, @_);
        return $uri;
    };
    
    # Note: user_exists and check_user_roles methods are available via controller('Root')
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto', "Starting auto action with temporary uri_no_port helper");

    # Track application start
    $c->stash->{forwarder} = $c->req->path; # Store current path as potential redirect target
    $self->track_application_start($c);

    # Log the request path
    my $path = $c->req->path;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto', "Request path: '$path'");

    # Generate theme CSS files only when missing (avoids -r/--reload restart loops:
    # writing root/static/css/themes/*.css was triggering dev server reload on first page).
    if (!$self->_theme_css_generated && $self->_theme_css_files_missing($c)) {
        # Backward-compatible bulk generator (optional: only if the method exists)
        if (ref $c->model('ThemeConfig') && $c->model('ThemeConfig')->can('generate_all_theme_css')) {
            $c->model('ThemeConfig')->generate_all_theme_css($c);
        } else {
            # Fallback: perform per-theme CSS generation using available definitions
            my $themes = $c->model('ThemeConfig')->get_all_themes($c);
            foreach my $theme_name (keys %$themes) {
                my $theme_id = $themes->{$theme_name}{id} || next;
                next unless $theme_id;
                my $css = $c->model('ThemeConfig')->generate_theme_css($c, $theme_id);
                my $dir = $c->model('ThemeConfig')->get_theme_css_directory($c);
                my $file = "$dir/$theme_name.css";
                require File::Path;
                unless (-d $dir) { File::Path::make_path($dir); }
                use File::Slurp;
                write_file($file, $css);
            }
        }
        $self->_theme_css_generated(1);
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto', "Generated all theme CSS files");
    }
    
    $self->setup_site($c);
    $self->set_theme($c);
    
    # Try to populate navigation data if the controller is available
    # This is done in a way that doesn't require explicit loading of the Navigation controller
    eval {
        # Check if the Navigation controller exists by trying to load it
        require Comserv::Controller::Navigation;
        
        # If we get here, the controller exists, so try to use it
        my $navigation = $c->controller('Navigation');
        if ($navigation) {
            $navigation->populate_navigation_data($c);
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto', "Navigation data populated");
        }
    };
    # Don't log errors here - if the controller isn't available, that's fine
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto', "Completed general setup tasks");

    # Call the index action only for the root path
    if ($path eq '/' || $path eq '') {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto', "Calling index action for root path");

        # Check if we have a ControllerName in the session that might cause issues
        my $ControllerName = $c->session->{ControllerName} || '';
        if ($ControllerName && $ControllerName ne 'Root') {
            # Verify the controller exists before proceeding
            my $controller_exists = 0;
            eval {
                my $controller = $c->controller($ControllerName);
                $controller_exists = 1 if $controller;
            };

            if (!$controller_exists) {
                $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'auto',
                    "Controller '$ControllerName' not found or not loaded. Setting ControllerName to 'Root'.");
                $c->session->{ControllerName} = 'Root';
                $c->stash->{ControllerName} = 'Root';
            }
        }

        $self->index($c);
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto', "Completed auto action");
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto',
        "FINAL CHECK: site_display_name='" . ($c->stash->{site_display_name}//'UNDEF') . "'");
    return 1; # Allow the request to proceed
}

sub setup_debug_mode {
    my ($self, $c) = @_;

    if (defined $c->req->params->{debug}) {
        $c->session->{debug_mode} = $c->session->{debug_mode} ? 0 : 1;
    }
    $c->stash->{debug_mode} = $c->session->{debug_mode};
}

sub send_email {
    my ($self, $c, $params) = @_;

    # Log the email attempt
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
        "Attempting to send email to: " . $params->{to} . " with subject: " . $params->{subject});

    # First try to use the Mail model which gets SMTP config from the database
    try {
        # Use the Mail model to send the email
        my $result = $c->model('Mail')->send_email(
            $c,
            $params->{to},
            $params->{subject},
            $params->{body},
            $params->{site_id}
        );
        
        if ($result) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
                "Email sent successfully to: " . $params->{to} . " using Mail model");
            return 1;
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'send_email',
                "Mail model returned false. Trying fallback method.");
        }
    } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'send_email',
            "Mail model failed: $_. Trying fallback method.");
            
        # Try to use a fallback SMTP configuration with Net::SMTP
        try {
            require Net::SMTP;
            require MIME::Lite;
            require Authen::SASL;
            
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
                "Falling back to hardcoded email config using Net::SMTP");
            
            # Get fallback SMTP configuration from app config
            my $smtp_host = $c->config->{FallbackSMTP}->{host} || '192.168.1.129';  # Use IP directly instead of hostname
            my $smtp_port = $c->config->{FallbackSMTP}->{port} || 587;
            my $smtp_user = $c->config->{FallbackSMTP}->{username} || 'noreply@computersystemconsulting.ca';
            my $smtp_pass = $c->config->{FallbackSMTP}->{password} || '';
            my $smtp_ssl  = $c->config->{FallbackSMTP}->{ssl} || 'starttls';
            my $from_addr = $params->{from} || 'noreply@computersystemconsulting.ca';
            
            # Replace mail1.ht.home with IP if it's still in the config
            if ($smtp_host eq 'mail1.ht.home') {
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
                    "Replacing mail1.ht.home with 192.168.1.129 in fallback SMTP");
                $smtp_host = '192.168.1.129';
            }
            
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
                "Using fallback SMTP with Net::SMTP: $smtp_host:$smtp_port");
            
            # Create a MIME::Lite message
            my $msg = MIME::Lite->new(
                From    => $from_addr,
                To      => $params->{to},
                Subject => $params->{subject},
                Type    => 'text/plain',
                Data    => $params->{body}
            );
            
            # Connect to the SMTP server with debug enabled
            my $smtp = Net::SMTP->new(
                $smtp_host,
                Port => $smtp_port,
                Debug => 1,
                Timeout => 30
            );
            
            unless ($smtp) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'send_email',
                    "Could not connect to SMTP server $smtp_host:$smtp_port: $!");
                return 0; # Return failure instead of dying
            }
            
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
                "Connected to SMTP server $smtp_host:$smtp_port");
            
            # Start TLS if needed
            if ($smtp_ssl eq 'starttls') {
                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
                    "Starting TLS");
                $smtp->starttls() or die "STARTTLS failed: " . $smtp->message();
            }
            
            # Authenticate if credentials are provided
            if ($smtp_user && $smtp_pass) {
                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
                    "Authenticating as $smtp_user");
                $smtp->auth($smtp_user, $smtp_pass) or die "Authentication failed: " . $smtp->message();
            }
            
            # Send the email
            $smtp->mail($from_addr) or die "FROM failed: " . $smtp->message();
            $smtp->to($params->{to}) or die "TO failed: " . $smtp->message();
            $smtp->data() or die "DATA failed: " . $smtp->message();
            $smtp->datasend($msg->as_string()) or die "DATASEND failed: " . $smtp->message();
            $smtp->dataend() or die "DATAEND failed: " . $smtp->message();
            $smtp->quit() or die "QUIT failed: " . $smtp->message();
            
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
                "Email sent successfully to: " . $params->{to} . " using Net::SMTP fallback method");
            
            # Store success message in stash
            $c->stash->{status_msg} = "Email sent successfully via Net::SMTP fallback method";
            return 1;
        } catch {
            # Both methods failed
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_email',
                "All email sending methods failed. Fallback error: $_");
                
            # Add to debug messages
            $c->stash->{debug_msg} = "Email sending failed: $_";
            return 0;
        }
    }
    
    return 1;
}

sub setup_site {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'setup_site', "Starting setup_site action");

    # Initialize debug_errors array if it doesn't exist
    $c->stash->{debug_errors} //= [];

    my $SiteName = $c->session->{SiteName};

    # Get the current domain
    my $domain = $c->req->uri->host;
    $domain =~ s/:.*//;  # Remove port if present
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'setup_site', "Extracted domain: $domain");

    # Store domain in session for debugging
    $c->session->{Domain} = $domain;

    if (!defined $SiteName || $SiteName eq 'none' || $SiteName eq 'root') {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'setup_site', "SiteName is either undefined, 'none', or 'root'. Proceeding with domain extraction and site domain retrieval");

        # Get the domain from the sitedomain table
        my $site_domain = $c->model('Site')->get_site_domain($c, $domain);

        if ($site_domain) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'setup_site', "Found site domain for $domain");

            my $site_id = $site_domain->site_id;
            my $site = $c->model('Site')->get_site_details($c, $site_id);

            if ($site) {
                $SiteName = $site->name;
                $c->stash->{SiteName} = $SiteName;
                $c->session->{SiteName} = $SiteName;

                # Set ControllerName based on the site's home_view
                my $home_view = $site->home_view;
                $home_view = 'SiteHome' if !defined $home_view || $home_view eq '';

                # Verify the controller exists before setting it
                my $controller_exists = 0;
                eval {
                    my $controller = $c->controller($home_view);
                    $controller_exists = 1 if $controller;
                };

                if ($controller_exists) {
                    $c->stash->{ControllerName} = $home_view;
                    $c->session->{ControllerName} = $home_view;
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'setup_site', "ControllerName set to: $home_view");
                } else {
                    # If controller doesn't exist, fall back to Root
                    $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'setup_site',
                        "Controller '$home_view' not found or not loaded. Falling back to 'Root'.");
                    $c->stash->{ControllerName} = 'Root';
                    $c->session->{ControllerName} = 'Root';
                }
            }
        } elsif ($c->stash->{domain_error}) {
            # We have a specific domain error from the get_site_domain method
            my $domain_error = $c->stash->{domain_error};
            my $error_type = $domain_error->{type};
            my $error_msg = $domain_error->{message};
            my $technical_details = $domain_error->{technical_details};
            my $action_required = $domain_error->{action_required} || "Please contact the system administrator.";

            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'setup_site',
                "DOMAIN ERROR ($error_type): $error_msg - $technical_details");

            # Set default site for error handling
            $SiteName = 'CSC'; # Default to CSC
            $c->stash->{SiteName} = $SiteName;
            $c->session->{SiteName} = $SiteName;

            # Force Root controller to show error page
            $c->stash->{ControllerName} = 'Root';
            $c->session->{ControllerName} = 'Root';

            # Set up site basics to get admin email
            $self->site_setup($c, $SiteName);

            # Set flash error message to ensure it's displayed
            $c->flash->{error_msg} = "Domain Error: $error_msg";

            # Send email notification to admin
            if (my $mail_to_admin = $c->stash->{mail_to_admin}) {
                my $email_params = {
                    to      => $mail_to_admin,
                    from    => $mail_to_admin,
                    subject => "URGENT: Comserv Domain Configuration Required",
                    body    => "Domain Error: $error_msg\n\n" .
                               "Domain: $domain\n" .
                               "Error Type: $error_type\n\n" .
                               "ACTION REQUIRED: $action_required\n\n" .
                               "Technical Details: $technical_details\n\n" .
                               "Time: " . scalar(localtime) . "\n" .
                               "IP Address: " . ($c->req->address || 'unknown') . "\n" .
                               "User Agent: " . ($c->req->user_agent || 'unknown') . "\n\n" .
                               "This is a configuration error that needs to be fixed for proper site operation."
                };

                # Try to send email but don't let it block the application if it fails
                eval {
                    if ($self->send_email($c, $email_params)) {
                        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'setup_site',
                            "Sent admin notification email about domain error: $error_type for $domain");
                    } else {
                        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'setup_site',
                            "Failed to send admin email notification about domain error: $error_type for $domain");
                        
                        # Add to debug messages
                        push @{$c->stash->{debug_msg}}, "Failed to send admin notification email. Check SMTP configuration.";
                    }
                };
                
                # Log any errors from the email sending attempt but continue processing
                if ($@) {
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'setup_site',
                        "Exception while sending admin email notification: $@");
                    
                    # Add to debug messages
                    push @{$c->stash->{debug_msg}}, "Email error: $@";
                }
            }

            # Display error page with clear message about the domain configuration issue
            $c->stash->{template} = 'error.tt';
            $c->stash->{error_title} = "Domain Configuration Error";
            $c->stash->{error_msg} = $error_msg;
            $c->stash->{admin_msg} = "The administrator has been notified of this issue.";
            $c->stash->{technical_details} = $technical_details;
            $c->stash->{action_required} = $action_required;

            # Add debug message that will be displayed to admins
            $c->stash->{debug_msg} = [] unless ref $c->stash->{debug_msg} eq 'ARRAY';
            push @{$c->stash->{debug_msg}}, "Domain Error ($error_type): $technical_details";

            # Detach to the error template and stop processing
            $c->detach($c->view('TT')); # Clean exit - no forward() to avoid infinite loop
        } else {
            # Generic error case (should not happen with our improved error handling)
            my $error_msg = "DOMAIN ERROR: '$domain' not found in sitedomain table";
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'setup_site', $error_msg);

            # Add to debug_errors if not already there
            unless (grep { $_ eq $error_msg } @{$c->stash->{debug_errors}}) {
                push @{$c->stash->{debug_errors}}, $error_msg;
            }

            # Set default site for error handling
            $SiteName = 'CSC'; # Default to CSC
            $c->stash->{SiteName} = $SiteName;
            $c->session->{SiteName} = $SiteName;

            # Force Root controller to show error page
            $c->stash->{ControllerName} = 'Root';
            $c->session->{ControllerName} = 'Root';

            # Set up site basics to get admin email
            $self->site_setup($c, $SiteName);

            # Send email notification to admin
            if (my $mail_to_admin = $c->stash->{mail_to_admin}) {
                my $email_params = {
                    to      => $mail_to_admin,
                    from    => $mail_to_admin,
                    subject => "URGENT: Comserv Domain Configuration Required",
                    body    => "Domain Error: Domain not found in sitedomain table\n\n" .
                               "Domain: $domain\n" .
                               "Error Type: domain_missing\n\n" .
                               "ACTION REQUIRED: Please add this domain to the sitedomain table and associate it with the appropriate site.\n\n" .
                               "Technical Details: The domain '$domain' needs to be added to the sitedomain table.\n\n" .
                               "Time: " . scalar(localtime) . "\n" .
                               "IP Address: " . ($c->req->address || 'unknown') . "\n" .
                               "User Agent: " . ($c->req->user_agent || 'unknown') . "\n\n" .
                               "This is a configuration error that needs to be fixed for proper site operation."
                };

                if ($self->send_email($c, $email_params)) {
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'setup_site',
                        "Sent admin notification email about domain error for $domain");
                } else {
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'setup_site',
                        "Failed to send admin email notification about domain error for $domain");
                }
            }

            # Display error page with clear message about the domain configuration issue
            $c->stash->{template} = 'error.tt';
            $c->stash->{error_title} = "Domain Configuration Error";
            $c->stash->{error_msg} = "This domain ($domain) is not properly configured in the system.";
            $c->stash->{admin_msg} = "The administrator has been notified of this issue.";
            $c->stash->{technical_details} = "The domain '$domain' needs to be added to the sitedomain table.";
            $c->stash->{action_required} = "Please add this domain to the sitedomain table and associate it with the appropriate site.";

            # Add debug message that will be displayed to admins
            $c->stash->{debug_msg} = [] unless ref $c->stash->{debug_msg} eq 'ARRAY';
            push @{$c->stash->{debug_msg}}, "Domain '$domain' not found in sitedomain table. Please add it using the Site Administration interface.";

            # Set flash error message to ensure it's displayed
            $c->flash->{error_msg} = "Domain Error: This domain ($domain) is not properly configured in the system.";

            # Detach to the error template and stop processing
            $c->detach($c->view('TT')); # Clean exit - no forward() to avoid infinite loop
        }
    }

    $self->site_setup($c, $c->session->{SiteName});
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'setup_site', 'Completed site setup');
}

# is_local_host($host): same rule as the PSGI wrapper (Comserv::Util::PortlessHost): IP literal, localhost, single-label,
# dev.*, *.local/.lan/.internal/.test/... keep their port; public domains do not.
sub is_local_host { require Comserv::Util::PortlessHost; return Comserv::Util::PortlessHost::is_port_exempt_host($_[0]) }
# host_with_port($host, $port): "host:port" for local addresses (non-80/443), plain "host" for public domains.
sub host_with_port {
    my ($h, $port) = @_;
    $h //= '';
    return $h unless $port && $port != 80 && $port != 443;
    return is_local_host($h) ? "$h:$port" : $h;
}

sub site_setup {
    my ($self, $c, $SiteName) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup', "SiteName (input): '" . (defined $SiteName ? $SiteName : 'UNDEF') . "'");
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup', 'MARKER: site_setup instrumentation active v1');

    # Get the current domain for HostName
    my $domain = $c->req->uri->host;
    my $port = $c->req->uri->port;
    # Oct 30 2026 (Shanta): a real domain never carries the dev port (https://computersystemconsulting.ca:4006/... breaks
    # behind Cloudflare); a local address (IP, localhost, *.local, single-label host) keeps it or it will not connect.
    my $host_port = host_with_port($domain, $port);

    # Set a default HostName based on the current domain
    my $fwd_proto = lc($c->req->header('X-Forwarded-Proto') // '');
    my $protocol = ($c->req->secure || ($fwd_proto eq 'https' && !is_local_host($domain))) ? 'https' : 'http';
    my $default_hostname = "$protocol://$host_port";
    $c->stash->{HostName} = $default_hostname;
    $c->session->{Domain} = $domain;

    # Log key context prior to DB lookup
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup',
        "Context: Domain='$domain', Session.SiteName='" . ($c->session->{SiteName}//'UNDEF') . "', Stash.SiteName='" . ($c->stash->{SiteName}//'UNDEF') . "'");

    # Using Catalyst's built-in proxy configuration for URLs without port
    # This is configured in Comserv.pm with using_frontend_proxy and ignore_frontend_proxy_port
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup', "Using Catalyst's built-in proxy configuration for URLs without port");

    # Test the configuration by generating a sample URL
    my $test_url = $c->uri_for('/test');
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup', "Test URL: $test_url");

    $c->stash->{debug_msg} = [] unless ref $c->stash->{debug_msg} eq 'ARRAY';

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup', "Set default HostName: $default_hostname");

    # Primary attempt: lookup by SiteName (as provided)
    my $site = $c->model('Site')->get_site_details_by_name($c, $SiteName);
    if (!defined $site) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'site_setup',
            "No site found by name='" . (defined $SiteName ? $SiteName : 'UNDEF') . "'. Attempting domain-based resolution for '$domain'.");
        # Fallback: resolve via domain to site_id then fetch details
        my $site_domain = eval { $c->model('Site')->get_site_domain($c, $domain) };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'site_setup', "get_site_domain error: $@");
        }
        if ($site_domain) {
            my $site_id = eval { $site_domain->site_id };
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup', "Resolved site_id via domain: '" . (defined $site_id ? $site_id : 'UNDEF') . "'");
            if (defined $site_id) {
                $site = eval { $c->model('Site')->get_site_details($c, $site_id) };
                if ($@) {
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'site_setup', "get_site_details error: $@");
                }
            }
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'site_setup', "Domain-based resolution failed for domain '$domain'");
        }
    }

    unless (defined $site) {
        # Downgrade to 'warn' for local/script (bot) callers: a bad X-Sitename
        # from a curl script is a caller mistake, not a server fault — it must
        # not page helpdesk / create an error-audit todo every time (todo 2243).
        my $_remote = $c->req->address // '';
        my $_is_local = ($_remote eq '127.0.0.1' || $_remote eq '::1' || $_remote =~ /^192\.168\.1\./);
        my $_level = $_is_local ? 'warn' : 'error';
        $self->logging->log_with_details($c, $_level, __FILE__, __LINE__, 'site_setup', "No site could be resolved. SiteName='" . ($SiteName//'UNDEF') . "', Domain='" . ($domain//'UNDEF') . "'");

        # Ensure site_display_name is never missing in stash/session, even on failure
        my $fallback_display = $c->stash->{SiteName} || $c->session->{SiteName} || 'Site';
        $c->stash->{SiteDisplayName}   = $fallback_display;
        $c->stash->{site_display_name} = $fallback_display;
        $c->session->{site_display_name} = $fallback_display;

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup',
            "STASH_CHECK: site_display_name='" . ($c->stash->{site_display_name}//'UNDEF') .
            "', SiteDisplayName='" . ($c->stash->{SiteDisplayName}//'UNDEF') . "' (fallback)");

        # Set default values for other critical variables
        $c->stash->{ScriptDisplayName} = 'Site';
        $c->stash->{css_view_name} = '/static/css/default.css';
        $c->stash->{mail_to_admin} = 'admin@computersystemconsulting.ca';
        $c->stash->{mail_replyto} = 'helpdesk.computersystemconsulting.ca';

        # Add debug information
        $c->stash->{debug_errors} //= [];
        push @{$c->stash->{debug_errors}}, "ERROR: No site found (by name or domain).";

        # Ensure debug_msg is always an array
        $c->stash->{debug_msg} = [] unless ref $c->stash->{debug_msg} eq 'ARRAY';
        push @{$c->stash->{debug_msg}}, "Using default site settings because no site was resolved for '" . ($SiteName//"UNDEF") . "'";

        return;
    }

    # Log ALL site values we care about for diagnostics
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup',
        "SITE RECORD: id='" . ($site->can('id') ? ($site->id//'UNDEF') : 'NA') .
        "' name='" . ($site->can('name') ? ($site->name//'UNDEF') : 'NA') .
        "' site_display_name='" . ($site->can('site_display_name') ? ($site->site_display_name//'UNDEF') : 'NA') .
        "' css_view_name='" . ($site->can('css_view_name') ? ($site->css_view_name//'UNDEF') : 'NA') .
        "' mail_to_admin='" . ($site->can('mail_to_admin') ? ($site->mail_to_admin//'UNDEF') : 'NA') .
        "' mail_replyto='" . ($site->can('mail_replyto') ? ($site->mail_replyto//'UNDEF') : 'NA') .
        "' document_root_url='" . ($site->can('document_root_url') ? ($site->document_root_url//'UNDEF') : 'NA') .
        "' home_view='" . ($site->can('home_view') ? ($site->home_view//'UNDEF') : 'NA') . "'");

    my $css_view_name     = $site->can('css_view_name')     ? ($site->css_view_name || '/static/css/default.css') : '/static/css/default.css';
    my $site_display_name = $site->can('site_display_name') ? $site->site_display_name : undef;
    my $mail_to_admin     = $site->can('mail_to_admin')     ? ($site->mail_to_admin || 'admin@computersystemconsulting.ca') : 'admin@computersystemconsulting.ca';
    my $mail_replyto      = $site->can('mail_replyto')      ? ($site->mail_replyto || 'helpdesk.computersystemconsulting.ca') : 'helpdesk.computersystemconsulting.ca';
    my $site_name         = $site->can('name')              ? ($site->name || $SiteName) : $SiteName;

    # If site has a document_root_url, use it for HostName
    if ($site->can('document_root_url') && $site->document_root_url && $site->document_root_url =~ /^https?:/i) {
        $c->stash->{HostName} = $site->document_root_url;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup',
            "Set HostName from document_root_url: " . $site->document_root_url);
    }

    # Get theme from canonical ThemeConfig
    my $theme_name = $c->model('ThemeConfig')->get_site_theme($c, $site_name);

    # Set theme in stash for Header.tt to use
    $c->stash->{theme_name} = $theme_name;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup',
        "Set theme_name in stash: $theme_name");

    # Write resolved values to stash/session
    $c->stash->{SiteDisplayName}   = $site_display_name;
    $c->stash->{site_display_name} = $site_display_name;
    $c->stash->{css_view_name}     = $css_view_name;
    $c->stash->{mail_to_admin}     = $mail_to_admin;
    $c->stash->{mail_replyto}      = $mail_replyto;
    $c->stash->{SiteName}          = $site_name;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup',
        "STASH_CHECK: site_display_name='" . ($c->stash->{site_display_name}//'UNDEF') .
        "', SiteDisplayName='" . ($c->stash->{SiteDisplayName}//'UNDEF') . "'");

    $c->session->{site_display_name} = $site_display_name;
    $c->session->{SiteName}          = $site_name;

    # Home controller: empty home_view → SiteHome (per-site template under root/SiteHome/)
    my $home_view = $site->can('home_view') ? $site->home_view : '';
    $home_view = 'SiteHome' if !defined $home_view || $home_view eq '';
    my $home_ctrl_ok = 0;
    eval { $home_ctrl_ok = 1 if $c->controller($home_view); };
    if ($home_ctrl_ok) {
        $c->stash->{ControllerName} = $home_view;
        $c->session->{ControllerName} = $home_view;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup',
            "ControllerName set to: $home_view");
    } else {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'site_setup',
            "Controller '$home_view' not found; using Root for home");
        $c->stash->{ControllerName} = 'Root';
        $c->session->{ControllerName} = 'Root';
    }

    # Log the final values being set for verification
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup',
        "STASHED: site_display_name='" . ($c->stash->{site_display_name}//'UNDEF') .
        "', SiteDisplayName='" . ($c->stash->{SiteDisplayName}//'UNDEF') .
        "', SiteName='" . ($c->stash->{SiteName}//'UNDEF') .
        "', css_view_name='" . ($c->stash->{css_view_name}//'UNDEF') . "'");

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'site_setup',
        "Completed site_setup action with HostName: " . $c->stash->{HostName});
}

sub debug :Path('/debug') {
    my ($self, $c) = @_;
    unless ($c->stash->{is_admin}) {
        $c->response->status(403);
        $c->stash(template => 'error.tt', error_msg => 'Access denied.');
        return;
    }
    my $site_name = $c->stash->{SiteName};
    $c->stash(template => 'debug.tt');
    $c->forward($c->view('TT'));
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'debug', "Admin debug page accessed");
}

sub accounts :Path('/accounts') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'accounts', "Accessing accounts page");

    $c->stash(template => 'accounts.tt');
    $c->forward($c->view('TT'));
}



# Special route for hosting


# This default method has been merged with the one at line 889

# Documentation routes are now handled directly by the Documentation controller
# See Comserv::Controller::Documentation

sub proxmox_servers :Path('proxmox_servers') :Args(0) {
    my ( $self, $c ) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'proxmox_servers', "Forwarding to ProxmoxServers controller");
    $c->forward('Comserv::Controller::ProxmoxServers', 'index');
}

sub proxmox :Path('proxmox') :Args(0) {
    my ( $self, $c ) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'proxmox', "Forwarding to Proxmox controller");
    $c->forward('Comserv::Controller::Proxmox', 'index');
}

# Handle both lowercase and uppercase versions of the route
sub proxymanager :Path('proxymanager') :Args(0) {
    my ( $self, $c ) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'proxymanager', "Forwarding to ProxyManager controller (lowercase)");
    $c->forward('Comserv::Controller::ProxyManager', 'index');
}

# Handle uppercase version of the route
sub ProxyManager :Path('ProxyManager') :Args(0) {
    my ( $self, $c ) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ProxyManager', "Forwarding to ProxyManager controller (uppercase)");
    $c->forward('Comserv::Controller::ProxyManager', 'index');
}

# Handle lowercase version of the route
sub hosting :Path('hosting') :Args(0) {
    my ( $self, $c ) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'hosting', "Forwarding to Hosting controller (lowercase)");
    $c->forward('Comserv::Controller::Hosting', 'index');
}

# Handle uppercase version of the route
sub Hosting :Path('Hosting') :Args(0) {
    my ( $self, $c ) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'Hosting', "Forwarding to Hosting controller (uppercase)");
    $c->forward('Comserv::Controller::Hosting', 'index');
}



sub reset_session :Global {
    my ( $self, $c ) = @_;

    # Log the session reset request
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'reset_session',
        "Session reset requested. Session ID: " . $c->sessionid);

    # Store the current SiteName for debugging
    my $old_site_name = $c->session->{SiteName} || 'none';

    # Clear the entire session
    $c->delete_session("User requested session reset");

    # Create a new session
    $c->session->{reset_time} = time();
    $c->session->{debug_mode} = 1; # Enable debug mode by default after reset

    # Log the new session
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'reset_session',
        "New session created. Session ID: " . $c->sessionid . ", Old SiteName: " . $old_site_name);

    # Redirect to home page
    $c->response->redirect($c->uri_for('/'));
}

# Request lifecycle: Begin - log request start
sub begin :Private {
    my ($self, $c) = @_;
    
    # Skip all site/session setup for health check endpoints.
    # Health checks run every 30s from Docker — no DB, no session, no logging needed.
    if ($c->req->path =~ m{^/?health(?:/|$)}) {
        return;
    }
    if (($c->req->path // '') =~ m{^(?:cgi-bin(?:/|$)|static/|favicon(?:/|$)|robots\.txt$|sitemap\.xml$|ads\.txt$|llms\.txt$|\.well-known/)}) {
        return;
    }
    # auto already refused guests; this only skips heavy begin work for camera_frame.
    if (($c->req->path // '') =~ m{^3d/printer_lan/camera_frame(?:/|$)}) {
        return;
    }

    # Publish a newer Studio build before the link is rendered, then name
    # that release in the href. The browser keeps the domain that served the page.
    my $ver_file = $c->path_to('root/static/app/version.json')->stringify;
    my $pub = eval { Comserv::Util::ApkDownload::publish_latest_build(tree_meta => $ver_file) };
    if ($@ || (ref $pub eq 'HASH' && $pub->{error})) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'begin',
            $@ || $pub->{error});
    }
    $c->stash->{phone_app_href} = Comserv::Util::ApkDownload::versioned_href(
        Comserv::Util::ApkDownload::meta_path($ver_file)
    );

    # Store request start time for timing analysis
    $c->stash->{_request_start_time} = time();
    $c->stash->{_request_start_hires} = [gettimeofday()];
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'begin', 
        "[REQUEST_START] Method: " . $c->req->method . 
        " Path: " . $c->req->path . 
        " Host: " . ($c->req->header('Host') // '(none)') . 
        " URI: " . $c->req->uri . 
        " at " . scalar(localtime($c->stash->{_request_start_time})));

    $self->_track_nav_back_url($c);

    # Ensure SiteName is established as early as possible for all routes
    eval {
        my $sn = $c->stash->{SiteName} // $c->session->{SiteName};
        unless (defined $sn && $sn ne '' && $sn ne 'none') {
            $self->fetch_and_set($c, 'SiteName');
            $sn = $c->stash->{SiteName} // $c->session->{SiteName};
        }
        # Always perform site_setup at begin to guarantee site_display_name in stash
        if (defined $sn && $sn ne '') {
            $self->site_setup($c, $sn);
        } else {
            # As absolute fallback, try with 'CSC' (commonly configured)
            $self->site_setup($c, 'CSC');
        }
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'begin',
            "BEGIN INIT: site_display_name='" . ($c->stash->{site_display_name}//'UNDEF') . "', SiteName='" . ($c->stash->{SiteName}//'UNDEF') . "'");
        my $sn_lc = lc( $c->stash->{SiteName} || $c->session->{SiteName} || '' );
        $c->stash->{show_features_nav} = ( $sn_lc eq 'csc' ) ? 1 : 0;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'begin', "BEGIN INIT ERROR: $@");
    }

    eval {
        my $nav = $c->controller('Navigation');
        $nav->_ensure_hosting_list_publicly_column($c) if $nav;
        my @ha = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search(
            { status => 'active' },
            { order_by => 'sitename' }
        )->all;
        $c->stash->{nav_hosting_accounts} = \@ha;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'begin', "DB ERROR loading hosting accounts: $@");
        $c->stash->{nav_hosting_accounts} = [];
    }

    eval {
        my $dbh  = $c->model('DBEncy')->storage->dbh;
        my $rows = $dbh->selectcol_arrayref(
            "SELECT DISTINCT todo_record_id FROM log WHERE end_time='00:00:00' AND status!=3"
        );
        my %at = map { $_ => 1 } @{ $rows || [] };
        $c->stash->{active_todos} = \%at;
    };
    if ($@) {
        $c->stash->{active_todos} = {};
    }
}

# Remember previous full-page GET so nav "Back" goes to the last page, not the current one.
# Skips /ai/, /navigation/, etc. — those AJAX polls were overwriting session history.
sub _track_nav_back_url {
    my ($self, $c) = @_;
    return unless $c->req->method eq 'GET';
    return if ($c->req->headers->header('X-Requested-With') || '') =~ /XMLHttpRequest/i;
    return if ($c->req->headers->header('Accept') || '') =~ m{application/json}i;
    return if $c->req->path =~ m{^/(?:static|api/|admin/health|health|ai/|navigation/|chat/)(?:/|$)}i;

    my $uri = $c->req->uri->path_query || '/';
    $uri =~ s/#.*//;

    my $last = $c->session->{_nav_last_uri};
    if (defined $last && $last ne '' && $last ne $uri) {
        $c->session->{nav_back_url} = $last;
    }
    $c->session->{_nav_last_uri} = $uri;

    my $back = $c->session->{nav_back_url} || '/';
    if ($back eq $uri) {
        my $ref = $c->req->referer || '';
        my $host = $c->req->uri->host || '';
        if ($ref =~ m{^https?://\Q$host\E(?::\d+)?(/[^?#]*)(\?[^#]*)?}i) {
            my $ref_uri = ($1 || '/') . ($2 || '');
            $back = $ref_uri if $ref_uri ne '' && $ref_uri ne $uri;
        }
    }
    $c->stash->{nav_back_url} = $back;
}

sub _port_label {
    my ($port) = @_;
    # Prefer short known labels for worktree branch names (helpdesk was HD on
    # legacy :4013; live helpdesk worktree is now :4009).
    my %branch_labels = (
        helpdesk             => 'HD',
        Documentation        => 'Do',
        aisystem             => "\x{1F916}",
        schema               => 'Sc',
        planning             => 'Pl',
        git                  => 'Gi',
        '3d'                 => '3D',
        DockerHA             => 'HA',
        InventoryAccounting  => 'IA',
    );
    # Single source of truth first: worktrees.json maps each live branch to its
    # port. Prefer %branch_labels, else first two letters of the branch name.
    my $cfg = eval { Comserv::Util::Git->_worktree_config };
    if ($cfg && $cfg->{branches}) {
        for my $name (sort keys %{$cfg->{branches}}) {
            my $b = $cfg->{branches}{$name};
            next unless $b && ($b->{port} || 0) == $port;
            return $branch_labels{$name} if exists $branch_labels{$name};
            return _branch_favicon_label($name);
        }
    }
    my %named = (
        3000 => 'PC',   # ProjectConfig
        4001 => 'IA',   # InventoryAccounting worktree
        4002 => 'HA',   # DockerHA
        4003 => '3D',   # 3d worktree
        4004 => 'Gi',   # git
        4005 => 'Pl',   # planning
        # 4006 is the aisystem worktree (AI system use) — show the AI robot
        # glyph instead of the stale 'FM' FileManagement label.
        4006 => "\x{1F916}",   # aisystem — AI robot
        4007 => 'Sc',   # schema
        4008 => 'Do',   # Documentation
        4009 => 'HD',   # helpdesk worktree (was zenflow :4013 HD)
        4010 => 'AI',   # AIChatSystem
        4011 => 'Cs',   # CssThemes
        4012 => 'En',   # ENCY
        4013 => 'HD',   # HelpDesk (legacy zenflow port — keep HD)
        4014 => 'Hp',   # HealthPlanning
        4015 => 'SH',   # ProdServerHealth
        4016 => 'Sc',   # Security
        4017 => 'Dc',   # Documentation (legacy)
        4018 => 'AP',   # APISystem
        4019 => 'BM',   # BMaster
        4020 => 'Ch',   # AIChatPlanInt
        4021 => 'In',   # InventorySystem
        4022 => 'DL',   # DevTimeLogging
        4030 => '3D',   # 3DPrinting
    );
    return $named{$port} if exists $named{$port};
    my $s = "$port";
    $s =~ s/0+$// if $s =~ /0+$/;
    if (length($s) > 2) { $s = substr($s, -2) }
    $s =~ s/^0// if length($s) == 2 && substr($s, 0, 1) eq '0';
    return $s || "$port";
}

sub _svg_text_color {
    my ($hex) = @_;
    $hex =~ s/^#//;
    return 'white' unless $hex =~ /^[0-9a-fA-F]{6}$/;
    my ($r, $g, $b) = map { hex($_) } ($hex =~ /(..)(..)(..)/);
    my $lum = (0.299 * $r + 0.587 * $g + 0.114 * $b) / 255;
    return $lum > 0.5 ? '#222222' : 'white';
}

sub port_favicon :Path('/favicon/port') :Args(1) {
    my ($self, $c, $port) = @_;

    unless ($port && $port =~ /^\d{1,5}$/ && $port > 0 && $port <= 65535) {
        $c->response->status(400);
        $c->response->content_type('text/plain');
        $c->response->body('Invalid port');
        return;
    }

    my @fallback_colors = (
        '#1565C0', '#2E7D32', '#E65100', '#6A1B9A',
        '#B71C1C', '#00695C', '#4E342E', '#37474F',
    );

    my $bg_param = $c->req->param('bg') || '';
    my $bg;
    if ($bg_param =~ /^[0-9a-fA-F]{6}$/) {
        $bg = '#' . lc($bg_param);
    } else {
        $bg = $fallback_colors[$port % 8];
    }

    my $label = _port_label($port);
    my $len   = length($label);
    my $fs    = $len == 1 ? 20 : $len == 2 ? 15 : 12;
    my $y     = $len == 1 ? 23 : $len == 2 ? 22 : 21;
    my $fg    = _svg_text_color($bg);

    my $svg = qq{<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
  <rect width="32" height="32" rx="4" fill="$bg"/>
  <text x="16" y="$y" text-anchor="middle" font-family="monospace,sans-serif" font-weight="bold" font-size="$fs" fill="$fg">$label</text>
</svg>};

    $c->response->content_type('image/svg+xml');
    $c->response->headers->header('Cache-Control' => 'public, max-age=3600');
    $c->response->body($svg);
}

sub helpdesk_favicon :Path('/favicon/helpdesk') :Args(0) {
    my ($self, $c) = @_;
    my $svg = q{<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
  <rect width="32" height="32" rx="4" fill="#1a7a4a"/>
  <text x="16" y="22" text-anchor="middle" font-family="monospace,sans-serif" font-weight="bold" font-size="13" fill="white">HD</text>
</svg>};
    $c->response->content_type('image/svg+xml');
    $c->response->headers->header('Cache-Control' => 'public, max-age=86400');
    $c->response->body($svg);
}

sub site_favicon :Path('/favicon/site') :Args(1) {
    my ($self, $c, $sitename) = @_;

    $sitename =~ s/[^A-Za-z0-9_-]//g;
    my $letter = uc(substr($sitename, 0, 1)) || '?';

    my @palette = (
        '#1565C0', '#2E7D32', '#E65100', '#6A1B9A',
        '#B71C1C', '#00695C', '#4E342E', '#37474F',
        '#AD1457', '#0277BD', '#558B2F', '#EF6C00',
    );
    my $sum = 0;
    $sum += ord($_) for split //, $sitename;
    my $bg = $palette[$sum % scalar(@palette)];
    my $fg = _svg_text_color($bg);

    my $svg = qq{<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
  <rect width="32" height="32" rx="4" fill="$bg"/>
  <text x="16" y="23" text-anchor="middle" font-family="sans-serif" font-weight="bold" font-size="20" fill="$fg">$letter</text>
</svg>};

    $c->response->content_type('image/svg+xml');
    $c->response->headers->header('Cache-Control' => 'public, max-age=86400');
    $c->response->body($svg);
}

sub _branch_favicon_label {
    my ($branch) = @_;
    return 'HD' if defined $branch && $branch =~ /^helpdesk$/i;
    # Split into words on separators AND camelCase boundaries:
    #   InventoryAccounting -> Inventory, Accounting -> "IA"
    #   comserv2-git-worktree -> c, g, w -> "CGW"
    my @parts = $branch =~ /[A-Z]+(?![a-z])|[A-Z][a-z]*|[a-z0-9]+/g;
    my $label = uc(join '', map { substr($_, 0, 1) } @parts);
    # Single-word branches keep their first two letters (e.g. "git" -> "GI")
    if (@parts == 1 && length($parts[0]) > 1) {
        $label = uc(substr($parts[0], 0, 2));
    }
    $label = substr($label, 0, 3);
    return $label || '?';
}

sub branch_favicon :Path('/favicon/branch') :Args(1) {
    my ($self, $c, $branch) = @_;

    $branch =~ s/[^A-Za-z0-9_-]//g;
    unless (length $branch) {
        $c->response->status(400);
        $c->response->content_type('text/plain');
        $c->response->body('Invalid branch');
        return;
    }

    # Deterministic colour per branch name so a given branch always looks the same
    my @palette = (
        '#1565C0', '#2E7D32', '#E65100', '#6A1B9A',
        '#B71C1C', '#00695C', '#4E342E', '#37474F',
        '#AD1457', '#0277BD', '#558B2F', '#EF6C00',
    );
    my $sum = 0;
    $sum += ord($_) for split //, $branch;
    my $bg = $palette[$sum % scalar(@palette)];
    my $fg = _svg_text_color($bg);

    my $label = _branch_favicon_label($branch);
    my $len = length($label);
    my $fs  = $len == 1 ? 20 : $len == 2 ? 16 : 12;
    my $y   = $len == 1 ? 24 : 22;

    # Use short label (not full branch name) so the badge stays readable.
    # helpdesk branch → HD (matches legacy :4013 / public HelpDesk domain).
    if (lc($branch) eq 'helpdesk') {
        $c->detach('helpdesk_favicon');
        return;
    }

    my $svg = qq{<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
  <rect width="32" height="32" rx="4" fill="$bg"/>
  <text x="16" y="$y" text-anchor="middle" font-family="monospace,sans-serif" font-weight="bold" font-size="$fs" fill="$fg">$label</text>
</svg>};

    $c->response->content_type('image/svg+xml');
    $c->response->headers->header('Cache-Control' => 'public, max-age=86400');
    $c->response->body($svg);
}

sub label_favicon :Path('/favicon/label') :Args(1) {
    my ($self, $c, $text) = @_;

    $text =~ s/[^A-Za-z0-9_-]//g;
    unless (length $text) {
        $c->response->status(400);
        $c->response->content_type('text/plain');
        $c->response->body('Invalid label');
        return;
    }

    # Optional ?bg=RRGGBB overrides the palette pick
    my @palette = (
        '#1565C0', '#2E7D32', '#E65100', '#6A1B9A',
        '#B71C1C', '#00695C', '#4E342E', '#37474F',
        '#AD1457', '#0277BD', '#558B2F', '#EF6C00',
    );
    my $bg_param = $c->req->param('bg') || '';
    my $bg;
    if ($bg_param =~ /^[0-9a-fA-F]{6}$/) {
        $bg = '#' . lc($bg_param);
    } else {
        my $sum = 0;
        $sum += ord($_) for split //, $text;
        $bg = $palette[$sum % scalar(@palette)];
    }
    my $fg = _svg_text_color($bg);

    # Uppercase for display; cap at 3 chars like the branch favicon
    my $label = uc(substr($text, 0, 3));
    my $len   = length($label);
    my $fs    = $len == 1 ? 20 : $len == 2 ? 16 : 12;
    my $y     = $len == 1 ? 24 : 22;

    my $svg = qq{<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
  <rect width="32" height="32" rx="4" fill="$bg"/>
  <text x="16" y="$y" text-anchor="middle" font-family="monospace,sans-serif" font-weight="bold" font-size="$fs" fill="$fg">$label</text>
</svg>};

    $c->response->content_type('image/svg+xml');
    $c->response->headers->header('Cache-Control' => 'public, max-age=86400');
    $c->response->body($svg);
}

sub end : ActionClass('RenderView') {
    my ($self, $c) = @_;

    # #2618: one low-noise line per login/admin request (Host seen, backend, pid, status).
    eval { Comserv::Util::RequestTrace->log_request($c, $self->logging) };

    # Login-return: a protected page that bounced a GET to /user/login without
    # return_to/destination → remember where the user was going.
    eval {
        my $loc = $c->res->location // '';
        if ($loc =~ m{/user/login(?:\?|$)} && $loc !~ /[?&](?:return_to|destination)=/
            && uc($c->req->method || 'GET') eq 'GET' && !$c->session->{username}) {
            my $u = $c->controller('User');
            my $p = $u && $u->can('_safe_return_path')
                ? $u->_safe_return_path($c, $c->req->uri->path_query) : '';
            $c->session->{login_return_path} = $p if $p;
        }
    };

    # Intercept unhandled Catalyst errors and render a friendly error page —
    # but only in production (CATALYST_DEBUG=0). In debug mode, let Catalyst
    # show its full error page so developers can see the real stack trace.
    #
    # NOTE: $c->debug is a class method set by the -Debug plugin flag, NOT by
    # the 'debug' config key.  We therefore also check the config hash and the
    # CATALYST_DEBUG env var so that CATALYST_DEBUG=1 works without recompiling.
    my $catalyst_debug = $c->debug || $c->config->{debug} || $ENV{CATALYST_DEBUG} || 0;
    my $app_debug      = $c->session->{debug_mode} || 0;   # session-level admin debug

    if (@{$c->error || []} && !$c->response->body && !$catalyst_debug) {
        my @errors   = @{$c->error};
        my $err_text = join(' | ', map { defined $_ ? "$_" : 'UNDEF' } @errors);

        # Noise/security patterns — do NOT log to HealthLogger (no todo created)
        my $is_noise = (
            $err_text =~ /invalid session id/i                  ||
            $err_text =~ /Tried to set invalid session/i        ||
            $err_text =~ /couldn't render template.*not found/i
        );

        if ($is_noise) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'end',
                "Security/noise error (no todo): $err_text");
            $c->clear_errors;
            $c->response->status(400);
            $c->response->body('Bad Request');
            return;
        }

        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'end',
            "Unhandled application error: $err_text");

        eval {
            require Comserv::Util::HealthLogger;
            Comserv::Util::HealthLogger->log_health_event(
                undef, 'error', 'HTTP_ERROR',
                "Unhandled 500: $err_text",
                { sitename => ($c->stash->{SiteName} || '') }
            );
        };

        $c->clear_errors;
        $c->response->status(500);

        # Show the real error text to admins who have session debug_mode on —
        # production visitors always see the generic friendly message.
        my $user_msg = $app_debug
            ? "Application error: $err_text"
            : 'We encountered an error processing your request. '
            . 'The system administrator has been notified. '
            . 'Please try again in a few minutes, or use the Back button.';

        $c->stash(
            template    => 'error.tt',
            error_title => 'Temporary Service Issue',
            error_msg   => $user_msg,
        );
    }

    # Never try to render a template for redirect or no-content responses
    my $status = $c->response->status || 0;
    if ($status >= 300 && $status < 400) {
        return;
    }
    if ($status == 204) {
        return;
    }
    # Skip TT rendering if response body has already been set by the action
    # (covers JSON, plain text, AND actions that manually return full HTML like /ai/widget)
    if ($c->response->body) {
        return;
    }

    if ($c->res->content_type && $c->res->content_type =~ m{^text/html}i) {
        $c->res->headers->header(
            'Content-Security-Policy' => 
                "default-src 'self'; " .
                "script-src 'self' 'unsafe-inline' https://cdn.ckeditor.com; " .
                "style-src 'self' 'unsafe-inline'; " .
                "img-src 'self' data: https:; " .
                "font-src 'self'; " .
                "connect-src 'self' https://*.grammarly.com https://*.grammarly.io wss://*.grammarly.com wss://*.grammarly.io; " .
                "frame-src 'self'; " .
                "object-src 'none'; " .
                "base-uri 'self'; " .
                "form-action 'self' https://www.paypal.com https://www.sandbox.paypal.com;"
        );
    }
    
    # Calculate request duration
    if ($c->stash->{_request_start_time}) {
        my $duration = time() - $c->stash->{_request_start_time};
        my $status = $c->response->status || 'unknown';
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'end', 
            "[REQUEST_END] Method: " . $c->req->method . 
            " Path: " . $c->req->path . 
            " Status: " . $status . 
            " Duration: ${duration}s");
        
        # Warn if request took too long
        if ($duration > 5) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'end', 
                "[SLOW_REQUEST] Request took ${duration}s - may indicate database hang or processing issue");
        }
    }
}

# Default action for handling 404 errors
sub default :Path {
    my ($self, $c) = @_;

    my $requested_path = $c->req->path;

    # Manufacturing Traveler (todo #2399): Catalyst -r Module::Refresh reloads
    # method bodies but does NOT register NEW controller actions. Until the
    # :4003 worker is fully restarted, serve these paths from Root default so
    # /Accounting/manufacturing is reachable. Accounting.pm already has the
    # permanent Path('/Accounting/manufacturing') actions for post-restart.
    if ($requested_path =~ m{^Accounting/manufacturing(?:/(view|print)/([^/]+))?/?$}i) {
        my ($mfg_action, $mfg_order) = ($1, $2);
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'default',
            "Manufacturing traveler bridge path=/$requested_path action="
            . ($mfg_action // 'index') . " order=" . ($mfg_order // '-'));
        eval {
            require Comserv::Util::Manufacturing::Traveler;
            my $traveler = Comserv::Util::Manufacturing::Traveler->new;
            if (!$mfg_action) {
                my $open_orders = eval { $traveler->get_open_manufacturing_orders($c) } || [];
                $c->stash(
                    template    => 'Accounting/Manufacturing/index.tt',
                    open_orders => $open_orders,
                    title       => 'Manufacturing Orders - Print Farm Traveler',
                );
            }
            elsif ($mfg_action eq 'view') {
                my $data = $traveler->get_traveler_data($c, $mfg_order);
                $c->stash(
                    template => 'Accounting/Manufacturing/traveler_view.tt',
                    traveler => $data,
                    title    => "Manufacturing Traveler #$mfg_order",
                );
            }
            else {
                my $data = $traveler->get_traveler_data($c, $mfg_order);
                $c->stash(
                    template => 'Accounting/Manufacturing/traveler_print.tt',
                    traveler => $data,
                    title    => "Print Traveler #$mfg_order",
                );
            }
            $c->response->status(200);
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'default',
                "Manufacturing traveler bridge failed: $@");
            $c->response->status(500);
            $c->stash(
                template    => 'error.tt',
                error_title => 'Manufacturing Traveler Error',
                error_msg   => "Could not load manufacturing traveler: $@",
            );
        }
        return;
    }

    # Classify the requester for logging context
    my %req_info = Comserv::Util::Logging::extract_request_info($c);
    my $req_type    = $req_info{request_type} // 'unknown';
    my $ip          = $req_info{ip_address}   // '-';
    my $ua          = $req_info{user_agent}   // '-';
    my $method      = $req_info{request_method} // '-';
    my $referer     = $req_info{referer}      // '-';

    # Detect if the request targets a restricted admin path.
    # For security, a 404 (not a 403) is returned so the path's existence is not revealed.
    my $is_admin_path = ($requested_path =~ m{^/admin\b}i
                      || $requested_path =~ m{^/csc/admin\b}i);
    my $is_admin_user = $self->check_user_roles($c, 'admin');

    if ($is_admin_path && !$is_admin_user) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'default',
            "Stealth-404 for admin path '$requested_path' — "
            . "IP:$ip Type:$req_type Method:$method Referer:$referer");
        $c->response->status(404);
        $self->logging->log_access($c, 404);
        $c->stash(
            template    => 'error.tt',
            error_title => 'Page Not Found',
            error_msg   => 'The page you requested could not be found.',
        );
        return;
    }

    my $log_level = ($req_type eq 'scanner') ? 'warn'
                  : ($req_type eq 'bot')     ? 'info'
                  :                            'warn';

    $self->logging->log_with_details($c, $log_level, __FILE__, __LINE__, 'default',
        "404 Not Found: '$requested_path' — "
        . "IP:$ip Type:$req_type Method:$method Referer:$referer");

    $c->response->status(404);
    $self->logging->log_access($c, 404);
    $c->stash(
        template          => 'error.tt',
        error_title       => 'Page Not Found',
        error_msg         => "The page you requested could not be found: /$requested_path.",
        requested_path    => $requested_path,
        technical_details => '',
    );

    $c->stash->{debug_msg} = [] unless ref($c->stash->{debug_msg}) eq 'ARRAY';
    push @{$c->stash->{debug_msg}}, "Page not found: /$requested_path";
}

__PACKAGE__->meta->make_immutable;

1;

package Comserv::Util::LegacyDBIWrapper;

sub new {
    my ($class, $c) = @_;
    return bless { c => $c }, $class;
}

sub query {
    my ($self, $sql, @bind) = @_;
    my $c = $self->{c};
    return [] unless $c && $sql;
    my $results = [];
    eval {
        my $dbh = $c->model('DBEncy')->schema->storage->dbh;
        if ($dbh) {
            my $sth = $dbh->prepare($sql);
            if ($sth) {
                $sth->execute(@bind);
                while (my $row = $sth->fetchrow_hashref) {
                    push @$results, $row;
                }
            }
        }
    };
    if ($@) {
        $c->log->error("LegacyDBIWrapper error executing query [$sql]: $@");
    }
    return $results;
}

1;
