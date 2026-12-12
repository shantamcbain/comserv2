package Comserv::Controller::Admin::Nextcloud;

use Moose;
use namespace::autoclean -except => [qw(try catch finally)];
use Try::Tiny;
use Digest::SHA qw(sha256_hex);
use Comserv::Util::Logging;
use Comserv::Util::NextcloudAdmin;
use Comserv::Util::NextcloudBindings;
use Comserv::Util::AppTime;

BEGIN { extends 'Comserv::Controller::Base'; }

has 'logging' => (
    is      => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

sub begin :Private {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles} || [];
    unless ($c->session->{username} && ref $roles eq 'ARRAY') {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'begin',
            'Nextcloud dashboard denied: no session');
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        $c->detach;
        return;
    }
    unless (grep { $_ eq 'admin' || $_ eq 'developer' || $_ eq 'devops' } @$roles) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'begin',
            'Nextcloud dashboard denied: missing role');
        $c->response->redirect($c->uri_for('/'));
        $c->detach;
    }
}


sub _roles {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles} || [];
    return @$roles if ref $roles eq 'ARRAY';
    return grep { length } split /\s*,\s*/, $roles
        if defined $roles && !ref $roles;
    return ();
}

sub _is_admin {
    my ($self, $c) = @_;
    return (grep { $_ eq 'admin' } $self->_roles($c)) ? 1 : 0;
}

# Same session CSRF pattern as Admin::RolePermissions and Admin::CloudflareCache.
# The app has no shared CSRF helper.
sub _csrf_token {
    my ($self, $c) = @_;
    my $t = $c->session->{nextcloud_admin_csrf};
    unless ($t) {
        # 32 bytes from the kernel CSPRNG, no fallback: a token derived from the
        # clock, the pid and rand() when /dev/urandom cannot be read is guessable,
        # so fail the page instead of minting one.
        open my $fh, '<:raw', '/dev/urandom'
            or die "Cannot read /dev/urandom to mint the Nextcloud form token: $!\n";
        my $rand = '';
        while (length($rand) < 32) {
            my $got = read $fh, $rand, 32 - length($rand), length($rand);
            die "Short read from /dev/urandom while minting the Nextcloud form token\n"
                unless $got;
        }
        close $fh;
        $t = sha256_hex($rand);
        $c->session->{nextcloud_admin_csrf} = $t;
    }
    return $t;
}

sub _csrf_ok {
    my ($self, $c) = @_;
    return 0 unless uc($c->req->method // '') eq 'POST';
    my $want = $c->session->{nextcloud_admin_csrf};
    my $got  = $c->req->params->{csrf};
    return 0 unless defined $want && length $want && defined $got && !ref $got && length($got) == length($want);
    my $diff = 0;
    $diff |= ord(substr($want, $_, 1)) ^ ord(substr($got, $_, 1)) for 0 .. length($want) - 1;
    return $diff == 0 ? 1 : 0;
}

sub _require_write {
    my ($self, $c) = @_;
    unless ($self->_is_admin($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_require_write',
            'Nextcloud write denied: admin role required');
        return $self->_flash($c, 'error', 'Only an admin can change Nextcloud credentials or users.');
    }
    unless ($self->_csrf_ok($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_require_write',
            'Nextcloud write denied: CSRF token missing or wrong');
        return $self->_flash($c, 'error', 'Form expired or invalid. Please try again.');
    }
    return 1;
}

sub index :Path('/admin/infrastructure/nextcloud') :Args(0) {
    my ($self, $c) = @_;
    my $notice = delete $c->session->{nextcloud_admin_notice};
    my $picked = Comserv::Util::NextcloudAdmin::normalize_userid(
        $c->req->query_parameters->{user});
    my $snap = eval { Comserv::Util::NextcloudAdmin::snapshot(user => $picked) };
    if ($@ || ref $snap ne 'HASH') {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'index',
            'Nextcloud dashboard snapshot failed');
        $snap = {
            base_url            => Comserv::Util::NextcloudAdmin::base_url(),
            admin_user          => 'cscadmin',
            credentials         => 'unreadable',
            # This hash exists to survive a NextcloudAdmin failure. If deploy_facts
            # is what raised, an unprotected call here dies again and the dashboard
            # answers with an exception instead of the fault block.
            # undef (not {}) on failure: the template's `IF deploy` block hides the
            # card instead of rendering blank rows.
            deploy              => eval { Comserv::Util::NextcloudAdmin::deploy_facts() },
            status              => { ok => 0, error => 'Dashboard data could not be loaded.',
                                     title => 'Dashboard data could not be loaded',
                                     cause => 'The Nextcloud admin helper raised an error before it could check the server.',
                                     fix   => ['Check the Comserv app log for the NextcloudAdmin stack trace.'] },
            update              => { state => 'unknown', installed => '',
                                     error => 'Dashboard data could not be loaded.' },
            users               => [],
            groups              => [],
            assignable_groups   => [],
            apps                => [],
            ocs_error           => 'Dashboard data could not be loaded.',
        };
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index',
        'Loaded Nextcloud dashboard');

    # Is the running image behind the newest stable release on Docker Hub?
    # Only asked when the instance answered: a 503 means the fault block is the story.
    my $update = eval {
        Comserv::Util::NextcloudAdmin::update_check($snap->{status} && $snap->{status}{ok}
            ? ($snap->{status}{version} // '') : '');
    } || { state => 'unknown', installed => '', error => 'Update check failed' };
    $snap->{update} = $update;
    # Calendar bindings (#2892): which Nextcloud calendar is for which site/user/kind.
    my $schema = eval { $c->model('DBEncy') };
    my $b_ready = $schema ? Comserv::Util::NextcloudBindings->table_ready($schema) : 0;
    my @bindings = $b_ready ? Comserv::Util::NextcloudBindings->all($schema) : ();
    $c->stash(
        %$snap,
        bindings_ready   => $b_ready,
        bindings         => \@bindings,
        binding_kinds    => [@Comserv::Util::NextcloudBindings::KINDS],
        binding_dirs     => [@Comserv::Util::NextcloudBindings::DIRECTIONS],
        binding_seed     => [Comserv::Util::NextcloudBindings->seed_rows],
        notice       => $notice,
        nc_can_write => $self->_is_admin($c),
        nc_csrf      => $self->_csrf_token($c),
        nc_upgrade_csrf => $self->_csrf_token($c),
        template     => 'admin/infrastructure/nextcloud.tt',
    );
}

sub credentials :Path('/admin/infrastructure/nextcloud/credentials') :Args(0) {
    my ($self, $c) = @_;
    return $self->_deny_get($c) unless $c->req->method eq 'POST';
    return unless $self->_require_write($c);
    return $self->_flash($c, 'error', 'Tick the confirmation box. Nothing was saved.')
        unless ($c->req->body_parameters->{confirm} // '') eq 'yes';
    my $res = eval {
        Comserv::Util::NextcloudAdmin::save_credentials(
            $c->req->body_parameters->{app_password},
            $c->req->body_parameters->{admin_user},
            $c->session->{username},
        );
    };
    if ($@ || ref $res ne 'HASH') {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'credentials',
            'Nextcloud credential save failed');
        return $self->_flash($c, 'error', 'The app password was not saved.');
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'credentials',
        $res->{ok} ? 'Stored Nextcloud app password' : 'Nextcloud app password was not stored');
    return $self->_flash(
        $c,
        $res->{ok} ? 'ok' : 'error',
        $res->{ok} ? 'App password stored.' : ($res->{error} || 'The app password was not saved.'),
    );
}

sub user :Path('/admin/infrastructure/nextcloud/user') :Args(0) {
    my ($self, $c) = @_;
    return $self->_deny_get($c) unless $c->req->method eq 'POST';
    return unless $self->_require_write($c);
    return $self->_flash($c, 'error', 'Tick the confirmation box. Nothing was changed.')
        unless ($c->req->body_parameters->{confirm} // '') eq 'yes';
    my $action = $c->req->body_parameters->{action} // '';
    unless ($action =~ /\A(?:create|disable|enable|quota)\z/) {
        return $self->_flash($c, 'error', 'Unknown action. Nothing was changed.');
    }
    my $id = Comserv::Util::NextcloudAdmin::normalize_userid($c->req->body_parameters->{userid});
    return $self->_flash($c, 'error', 'User id is not valid. Nothing was changed.') unless $id;

    my $res = eval {
        if ($action eq 'create') {
            Comserv::Util::NextcloudAdmin::create_user({
                userid      => $id,
                password    => $c->req->body_parameters->{password},
                displayname => $c->req->body_parameters->{displayname},
                email       => $c->req->body_parameters->{email},
                quota       => $c->req->body_parameters->{quota},
                groups      => $c->req->body_parameters->{groups},
            });
        } elsif ($action eq 'quota') {
            Comserv::Util::NextcloudAdmin::set_quota($id, $c->req->body_parameters->{quota});
        } else {
            Comserv::Util::NextcloudAdmin::set_enabled($id, $action eq 'enable' ? 1 : 0);
        }
    };
    if ($@ || ref $res ne 'HASH') {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'user',
            "Nextcloud user action failed: $action");
        return $self->_flash($c, 'error', 'The change was not made.', $id);
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'user',
        "Nextcloud user action $action for $id: " . ($res->{ok} ? 'ok' : 'rejected'));
    my %done = (
        create  => 'User created.',
        disable => 'User disabled.',
        enable  => 'User enabled.',
        quota   => 'Quota updated.',
    );
    return $self->_flash(
        $c,
        $res->{ok} ? 'ok' : 'error',
        $res->{ok} ? $done{$action} : ($res->{error} || 'The change was not made.'),
        $id,
    );
}

# Add or edit one calendar binding (admin + CSRF, POST only). Never deletes;
# untick "enabled" to switch a binding off.
sub binding :Path('/admin/infrastructure/nextcloud/binding') :Args(0) {
    my ($self, $c) = @_;
    return $self->_deny_get($c) unless $c->req->method eq 'POST';
    return unless $self->_require_write($c);
    my $schema = $c->model('DBEncy');
    return $self->_flash($c, 'error', 'The calendar_binding table does not exist yet (run Schema Compare). Nothing saved.')
        unless Comserv::Util::NextcloudBindings->table_ready($schema);
    my $p = $c->req->body_parameters;
    my ($row, $err) = Comserv::Util::NextcloudBindings->normalize({ map { $_ => (ref $p->{$_} ? undef : $p->{$_}) }
        qw(nc_user calendar owner_nc_user label sitename username kind project_id project_code todo_type direction enabled) });
    return $self->_flash($c, 'error', "Not saved: $err.") unless $row;
    return $self->_flash($c, 'error', "Not saved: Comserv user '$row->{username}' does not exist.")
        unless $schema->resultset('User')->search({ username => $row->{username} })->count;
    return $self->_flash($c, 'error', "Not saved: project $row->{project_id} does not exist.")
        if $row->{project_id} && !$schema->resultset('Project')->find($row->{project_id});
    my $now = Comserv::Util::AppTime->now_utc;
    my $id = $p->{id} // '';
    my $res = eval {
        if ($id =~ /\A\d+\z/) {
            my $b = $schema->resultset('CalendarBinding')->find($id) or die "no such binding\n";
            $b->update({ %$row, updated_by => $c->session->{username}, updated_at => $now });
        } else {
            $schema->resultset('CalendarBinding')->create({ %$row, updated_by => $c->session->{username},
                created_at => $now, updated_at => $now });
        }
        1;
    };
    unless ($res) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'binding',
            "Calendar binding save failed for $row->{calendar}");
        return $self->_flash($c, 'error', 'Not saved (duplicate calendar or database error).');
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'binding',
        "Calendar binding saved: $row->{nc_user}/$row->{calendar} -> $row->{sitename}/$row->{username} $row->{kind} $row->{direction} enabled=$row->{enabled}");
    return $self->_flash($c, 'ok', "Binding for $row->{calendar} saved.");
}

sub _flash {
    my ($self, $c, $level, $text, $user) = @_;
    $c->session->{nextcloud_admin_notice} = { level => $level, text => $text };
    my $url = $user
        ? $c->uri_for('/admin/infrastructure/nextcloud', { user => $user })
        : $c->uri_for('/admin/infrastructure/nextcloud');
    $c->response->redirect($url);
    $c->detach;
}

sub _deny_get {
    my ($self, $c) = @_;
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_deny_get',
        'Rejected non-POST on a Nextcloud write path');
    $c->response->status(405);
    $c->response->content_type('text/plain; charset=UTF-8');
    $c->response->body('POST required');
    $c->detach;
}

__PACKAGE__->meta->make_immutable;

1;
