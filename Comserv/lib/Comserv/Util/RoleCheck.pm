package Comserv::Util::RoleCheck;
# 2026-12-07 (AF-12, todo #2982, Shanta approved): ONE shared permission check.
# Plan: Documentation/RolesAndAccessPlan.tt.
#
#   roles_for_site($c, $site)  the user's roles for a site = STORED users.roles
#                              (global) + active, unexpired user_site_roles for
#                              that site (site_id NULL = every site). Lower-cased,
#                              de-duplicated. NOT the session list (login merges only
#                              the login site's roles). Any failure => () : no access.
#   can($c, $capability, $site?)  true/false. Unknown capability => false + a warning.
#   shadow($c, $cap, $old, $where)  PHASE 1, LOG-ONLY. Computes can(); when it differs
#                              from the old check's result, logs one line tagged
#                              ROLECHECK-SHADOW. ALWAYS returns $old, so behaviour is
#                              unchanged. It never dies.
#
# Where the settings live (Shanta, Dec 7): the role -> capability map below is CODE.
# It is syntax-checked and tested, is never served to a browser, and a change to it
# only reaches production after it is committed and merged through the Git page,
# so a change made in one worktree is not applied everywhere at once. Which roles
# each PERSON holds stays in the database (users.roles, user_site_roles).
# Per-item reader roles (the Pages "roles" field, newsletter read-online) stay data
# driven and are NOT handled here.
#
# The starting map reproduces TODAY's behaviour exactly (see %CAPABILITIES notes).
# Admin gets every capability. Functions, not methods: RoleCheck::can($c, ...).
# (Calling Comserv::Util::RoleCheck->can($c, ...) also works.)
use strict;
use warnings;
use Scalar::Util qw(blessed);

# Test hook (like Util::AI::EditorAccess::ROLE_LOOKUP, which is also honoured):
# sub { my ($c, $site) = @_; return [ 'editor' ] }. Bypasses the DB and the cache.
our $ROLE_LOOKUP;

# capability => roles that hold it TODAY.
#   ai_editor                 Controller::AI2::_ai2_require_editor_role (session roles today)
#   ai_page_newsletter_helper Util::AI::EditorAccess (Chat "Page & newsletter helper")
#   edit_pages                Controller::Pages::_check_admin_access (create/edit pages)
#   edit_newsletters          Controller::Newsletter::_has_newsletter_admin_role
#   view_admin_pages          Util::AI::PageAccess::tier eq 'admin' (admin/developer pages in chat)
use constant CAPABILITIES => {
    ai_editor                 => [qw(admin developer)],
    ai_page_newsletter_helper => [qw(admin editor)],
    edit_pages                => [qw(admin developer editor)],
    edit_newsletters          => [qw(admin editor)],
    view_admin_pages          => [qw(admin developer)],
};

sub capabilities { return sort keys %{ CAPABILITIES() } }

# Roles that hold a capability (admin always included); () for an unknown one.
sub roles_for_capability {
    my ($cap) = @_;
    my $roles = CAPABILITIES()->{ $cap // '' } or return ();
    my %h = map { $_ => 1 } @$roles, 'admin';
    return sort keys %h;
}

sub current_site {
    my ($c) = @_;
    my $s = eval { $c->stash->{SiteName} } || eval { $c->session->{SiteName} } || '';
    $s =~ s/^\s+|\s+$//g;
    return $s;
}

sub _logged_in {
    my ($c) = @_;
    require Comserv::Util::AI::PageAccess;
    return Comserv::Util::AI::PageAccess->logged_in($c) ? 1 : 0;
}

sub _clean {
    my ($list) = @_;
    my %seen;
    return [ grep { !$seen{$_}++ } map { my $r = lc $_; $r =~ s/^\s+|\s+$//g; $r } grep { defined && !ref && length } @$list ];
}

# ($roles_arrayref, $ok). $ok is 0 when the lookup failed (roles is then []).
sub _lookup {
    my ($c, $site) = @_;
    return ([], 1) unless _logged_in($c);
    $site = current_site($c) unless defined $site && length $site;
    return ([], 1) unless defined $site && length $site;

    my $hook = $ROLE_LOOKUP;
    { no warnings 'once'; $hook ||= $Comserv::Util::AI::EditorAccess::ROLE_LOOKUP; }
    if ($hook) {
        my $r = eval { $hook->($c, $site) };
        return (ref $r eq 'ARRAY') ? (_clean($r), 1) : ([], 0);
    }

    my $uid = eval { $c->session->{user_id} };
    return ([], 1) unless defined $uid && $uid =~ /^\d+$/;

    my $cache = eval { $c->stash->{_rolecheck_roles} ||= {} };
    my $key   = "$uid|" . lc $site;
    return ($cache->{$key}, 1) if $cache && $cache->{$key};

    my $roles = eval {
        require Comserv::Util::AccessCheck;
        my $schema = $c->model('DBEncy');
        my $global = Comserv::Util::AccessCheck->stored_roles($schema, $uid);
        return undef unless $global;     # users table unreachable: fail closed
        my $local = Comserv::Util::AccessCheck->site_roles($schema, $uid, $site);
        _clean([ @$global, @{ $local || [] } ]);
    };
    return ([], 0) unless ref $roles eq 'ARRAY';
    $cache->{$key} = $roles if $cache;
    return ($roles, 1);
}

# Lower-case roles the user holds on $site (default: the current site).
# () when not logged in, the site is unknown, or the lookup fails.
sub roles_for_site {
    my ($c, $site) = _args(@_);
    my ($roles) = _lookup($c, $site);
    return wantarray ? @$roles : $roles;
}

# Allow both RoleCheck::f($c, ...) and RoleCheck->f($c, ...).
sub _args {
    shift if @_ && !ref $_[0] && defined $_[0] && $_[0] eq __PACKAGE__;
    return @_;
}

sub _decide {
    my ($c, $cap, $site) = @_;
    my $need = CAPABILITIES()->{ $cap // '' };
    return (0, [], 1, 0) unless $need;                       # (allowed, roles, ok, known)
    my ($roles, $ok) = _lookup($c, $site);
    my %have = map { $_ => 1 } @$roles;
    my $allowed = ($have{admin} || grep { $have{$_} } @$need) ? 1 : 0;
    return ($allowed, $roles, $ok, 1);
}

sub can {
    # UNIVERSAL::can compatibility: Comserv::Util::RoleCheck->can('shadow').
    if (@_ == 2 && !ref $_[0] && defined $_[0] && $_[0] eq __PACKAGE__ && defined $_[1] && !ref $_[1]) {
        return UNIVERSAL::can(@_);
    }
    my ($c, $cap, $site) = _args(@_);
    my ($allowed, $roles, $ok, $known) = _decide($c, $cap, $site);
    unless ($known) {
        _once($c, "unknown|" . ($cap // ''), sub {
            _log($c, 'warn', 'can', "RoleCheck: unknown capability '" . ($cap // '') . "' refused");
        });
        return 0;
    }
    return $allowed ? 1 : 0;
}

# ---------------------------------------------------------------------------
# PHASE 1: log-only comparison with an existing check.
# ---------------------------------------------------------------------------
sub shadow {
    my ($c, $cap, $old, $where) = _args(@_);
    eval {
        my $site = current_site($c);
        my ($new, $roles, $ok, $known) = _decide($c, $cap, $site);
        my $old_b = $old ? 1 : 0;
        if (!$known) {
            _once($c, "unknown|" . ($cap // ''), sub {
                _log($c, 'warn', 'shadow', "RoleCheck: unknown capability '" . ($cap // '') . "' (where=" . ($where // '?') . ')');
            });
        }
        elsif ($new != $old_b) {
            my $uid = eval { $c->session->{user_id} };
            my $sr  = eval { my $r = $c->session->{roles}; ref $r eq 'ARRAY' ? $r : [ split /[\s,;|]+/, ($r // '') ] } || [];
            my $msg = sprintf(
                'ROLECHECK-SHADOW mismatch cap=%s old=%s new=%s user_id=%s site=%s where=%s db_roles=[%s] session_roles=[%s]%s',
                $cap, ($old_b ? 'allow' : 'deny'), ($new ? 'allow' : 'deny'),
                (defined $uid && length $uid ? $uid : 'none'),
                (length $site ? $site : 'none'), ($where // '?'),
                join(',', @$roles), join(',', map { lc } grep { defined && length } @$sr),
                ($ok ? '' : ' reason=role_lookup_failed'));
            _once($c, "mismatch|$cap|" . ($where // '') . "|$old_b$new", sub { _log($c, 'warn', 'shadow', $msg) });
        }
        1;
    };
    return $old;
}

# Run $code once per request for $key (the same check is often called many times).
sub _once {
    my ($c, $key, $code) = @_;
    my $seen = eval { $c->stash->{_rolecheck_seen} ||= {} };
    return if $seen && $seen->{$key}++;
    $code->();
}

sub _log {
    my ($c, $level, $sub, $msg) = @_;
    eval {
        require Comserv::Util::Logging;
        Comserv::Util::Logging->instance->log_with_details($c, $level, __FILE__, __LINE__, $sub, $msg);
        1;
    };
}

1;
