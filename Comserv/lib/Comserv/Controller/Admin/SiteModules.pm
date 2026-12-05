package Comserv::Controller::Admin::SiteModules;

use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use Try::Tiny;
use Comserv::Util::Logging;
use Comserv::Util::NextcloudAdmin;

BEGIN { extends 'Comserv::Controller::Base'; }

has 'logging' => (
    is      => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

sub begin :Private {
    my ($self, $c) = @_;

    my $roles    = $c->session->{roles} || [];
    my $is_admin = $c->session->{is_admin}
                || (ref($roles) eq 'ARRAY' && grep { lc($_) eq 'admin' } @$roles)
                || (!ref($roles) && $roles =~ /\badmin\b/i);

    unless ($is_admin) {
        $c->res->redirect($c->uri_for('/user/login', { return_to => $c->req->uri }));
        $c->detach;
    }
}

sub index :Path('/admin/site_modules') :Args(0) {
    my ($self, $c) = @_;

    my $is_csc_admin = (uc($c->stash->{SiteName} || $c->session->{SiteName} || '') eq 'CSC')
                    && $c->stash->{is_admin};

    my @modules;
    try {
        my %search = $is_csc_admin ? () : (sitename => ($c->stash->{SiteName} || $c->session->{SiteName}));
        @modules = $c->model('DBEncy')->resultset('SiteModule')->search(
            \%search,
            { order_by => [qw(sitename module_name)] }
        )->all;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'index',
            "Failed to load site_modules: $_");
        $c->stash->{error} = "Could not load module list: $_";
    };

    my @sitenames;
    try {
        @sitenames = $c->model('DBEncy')->resultset('Site')
            ->search({}, { columns => ['name'], order_by => 'name' })
            ->get_column('name')->all;
    } catch {
        @sitenames = ('CSC');
    };

    my $addon_approval_count = 0;
    if ($is_csc_admin) {
        try {
            $addon_approval_count = scalar $self->_pending_addon_requests($c);
        } catch {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'index',
                "Approval queue count failed: $_");
        };
    }

    $c->stash(
        modules              => \@modules,
        sitenames            => \@sitenames,
        is_csc_admin         => $is_csc_admin,
        addon_approval_count => $addon_approval_count,
        template             => 'admin/site_modules/index.tt',
    );
}

sub toggle :Path('/admin/site_modules/toggle') :Args(0) {
    my ($self, $c) = @_;

    my $id      = $c->req->param('id');
    my $enabled = $c->req->param('enabled') ? 1 : 0;
    my $refused = '';

    if ($enabled && !$self->_is_csc_admin($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'toggle',
            "Refused enable id=$id — not a CSC admin");
        $c->flash->{error_msg} = 'Only a CSC admin can enable an add-on. Use the approval queue.';
        $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
        return $c->detach;
    }

    try {
        my $row = $c->model('DBEncy')->resultset('SiteModule')->find($id);
        if ($row && $enabled && !$self->_core_site_name($row->sitename)) {
            $refused = $row->sitename;
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'toggle',
                "Refused enable for site $refused — not 3d, CSC, or Shanta");
        } elsif ($row) {
            $row->update({ enabled => $enabled });
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'toggle',
                "site_modules id=$id set enabled=$enabled by " . ($c->session->{username} || 'unknown'));
        }
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'toggle',
            "Toggle failed for id=$id: $_");
    };

    if ($refused) {
        $c->flash->{error_msg} = "Add-ons are enabled only for 3d, CSC, and Shanta (refused $refused).";
        $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
        return $c->detach;
    }

    $c->res->redirect($c->uri_for('/admin/site_modules'));
    $c->detach;
}

sub set_min_role :Path('/admin/site_modules/set_min_role') :Args(0) {
    my ($self, $c) = @_;

    my $id       = $c->req->param('id');
    my $min_role = $c->req->param('min_role') || 'member';

    try {
        my $row = $c->model('DBEncy')->resultset('SiteModule')->find($id);
        if ($row) {
            $row->update({ min_role => $min_role });
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'set_min_role',
                "site_modules id=$id min_role=$min_role by " . ($c->session->{username} || 'unknown'));
        }
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'set_min_role',
            "set_min_role failed for id=$id: $_");
    };

    $c->res->redirect($c->uri_for('/admin/site_modules'));
    $c->detach;
}

sub add :Path('/admin/site_modules/add') :Args(0) {
    my ($self, $c) = @_;

    if ($c->req->method eq 'POST') {
        my $sitename    = $c->req->param('sitename')    || '';
        my $module_name = $c->req->param('module_name') || '';
        my $enabled     = $c->req->param('enabled')  ? 1 : 0;
        my $min_role    = $c->req->param('min_role')    || 'member';

        if ($module_name eq '_custom_') {
            $module_name = $c->req->param('module_name_custom') || '';
        }

        if ($sitename && $module_name) {
            if ($enabled) {
                my $canon = $self->_core_site_name($sitename);
                unless ($self->_is_csc_admin($c) && $canon) {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'add',
                        "Refused enable site=$sitename module=$module_name — CSC admin and core site required");
                    $c->flash->{error_msg} = 'Only a CSC admin can enable an add-on, and only for 3d, CSC, or Shanta. Use the approval queue.';
                    $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
                    return $c->detach;
                }
                $sitename = $canon;
            }
            try {
                $c->model('DBEncy')->resultset('SiteModule')->update_or_create(
                    {
                        sitename    => $sitename,
                        module_name => $module_name,
                        enabled     => $enabled,
                        min_role    => $min_role,
                    },
                    { key => 'site_module_unique' }
                );
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add',
                    "site_module added/updated: site=$sitename module=$module_name enabled=$enabled min_role=$min_role");
            } catch {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'add',
                    "add failed: $_");
            };
        }
        $c->res->redirect($c->uri_for('/admin/site_modules'));
        $c->detach;
    }

    $c->res->redirect($c->uri_for('/admin/site_modules'));
    $c->detach;
}

sub user_overrides :Path('/admin/site_modules/user_overrides') :Args(0) {
    my ($self, $c) = @_;

    my $filter_user = $c->req->param('username') || '';
    my $filter_site = $c->req->param('sitename') || '';

    my @overrides;
    try {
        my %where;
        $where{username} = $filter_user if $filter_user;
        $where{sitename} = $filter_site if $filter_site;
        unless ($c->stash->{is_admin} && uc($c->stash->{SiteName} || '') eq 'CSC') {
            $where{sitename} = $c->stash->{SiteName} || $c->session->{SiteName};
        }
        @overrides = $c->model('DBEncy')->resultset('UserModuleAccess')->search(
            \%where,
            { order_by => [qw(sitename username module_name)] }
        )->all;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'user_overrides',
            "Failed to load user_module_access: $_");
        $c->stash->{error} = "Could not load overrides: $_";
    };

    my @sitenames;
    try {
        @sitenames = $c->model('DBEncy')->resultset('Site')
            ->search({}, { columns => ['name'], order_by => 'name' })
            ->get_column('name')->all;
    } catch { @sitenames = ('CSC'); };

    $c->stash(
        overrides    => \@overrides,
        sitenames    => \@sitenames,
        filter_user  => $filter_user,
        filter_site  => $filter_site,
        template     => 'admin/site_modules/user_overrides.tt',
    );
}

sub grant_user :Path('/admin/site_modules/grant_user') :Args(0) {
    my ($self, $c) = @_;

    if ($c->req->method eq 'POST') {
        my $username    = $c->req->param('username')    || '';
        my $sitename    = $c->req->param('sitename')    || '';
        my $module_name = $c->req->param('module_name') || '';
        my $granted     = $c->req->param('granted') ? 1 : 0;

        if ($username && $sitename && $module_name) {
            try {
                $c->model('DBEncy')->resultset('UserModuleAccess')->update_or_create(
                    {
                        username    => $username,
                        sitename    => $sitename,
                        module_name => $module_name,
                        granted     => $granted,
                        granted_by  => $c->session->{username} || 'admin',
                    },
                    { key => 'user_module_unique' }
                );
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'grant_user',
                    "user_module_access: username=$username site=$sitename module=$module_name granted=$granted");
            } catch {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'grant_user',
                    "grant_user failed: $_");
            };
        }
    }

    $c->res->redirect($c->uri_for('/admin/site_modules/user_overrides'));
    $c->detach;
}

sub revoke_user :Path('/admin/site_modules/revoke_user') :Args(1) {
    my ($self, $c, $id) = @_;

    try {
        my $row = $c->model('DBEncy')->resultset('UserModuleAccess')->find($id);
        $row->delete if $row;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'revoke_user',
            "UserModuleAccess id=$id deleted by " . ($c->session->{username} || 'unknown'));
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'revoke_user',
            "revoke_user failed for id=$id: $_");
    };

    $c->res->redirect($c->uri_for('/admin/site_modules/user_overrides'));
    $c->detach;
}

sub _ensure_system_modules_table {
    my ($self, $c) = @_;
    eval {
        my $dbh = $c->model('DBEncy')->schema->storage->dbh;
        $dbh->do(q{
            CREATE TABLE IF NOT EXISTS `system_modules` (
                `key` VARCHAR(100) NOT NULL,
                `name` VARCHAR(255) NOT NULL,
                `owner` VARCHAR(100) NOT NULL,
                `description` TEXT,
                `route` VARCHAR(255) NOT NULL,
                `monthly_cost` DECIMAL(10,2) NOT NULL DEFAULT '0.00',
                `is_active` TINYINT(1) NOT NULL DEFAULT '1',
                `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                `updated_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
                PRIMARY KEY (`key`)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
        });
    };
}

sub _default_addon_catalog {
    return (
        { key => 'beekeeping', name => 'Beekeeping & Apiary Management', owner => 'BMaster', description => 'Track bee hives, apiaries, queen logs, and inspections.', route => '/apiary' },
        { key => 'planning', name => 'AI Planning & Project System', owner => 'CSC', description => 'Advanced project planning, todo tracking, and AI-assisted workflows.', route => '/todo' },
        { key => 'accounting', name => 'Accounting & Ledger System', owner => 'CSC', description => 'Chart of accounts, general ledger entries, inventory items, and suppliers.', route => '/Accounting' },
        { key => 'ency', name => 'Encyclopedia & Herbal Database', owner => 'ENCY', description => 'Share scientific crop data, botanical encyclopedia, and medicinal herb logs.', route => '/ency' },
        { key => 'healthkitchen', name => 'Health Kitchen', owner => 'ENCY', description => 'Personal pantry of foods and herbs, ENCY-linked knowledge, and wellness menus from active symptoms.', route => '/healthkitchen' },
        { key => 'ecommerce', name => 'E-Commerce & Store', owner => 'CSC', description => 'Sell products, list items, handle currency checkout, and manage shipping.', route => '/shop' },
        { key => 'helpdesk', name => 'HelpDesk Support & Guide system', owner => 'CSC', description => 'Issue ticket tracking, linux guides, and support desk system.', route => '/helpdesk' },
        { key => 'foraging', name => 'Foraging & Wild Harvesting Log', owner => 'Forager', description => 'Map and log foraging spots, wild harvest logs, and seasonal wild botany.', route => '/foraging' },
        { key => 'brew', name => 'Brew — Brewhouse Management', owner => 'Brew', description => 'Beer, mead, wine, and brewhouse operations. Use brew.yourdomain.com.', route => '/brew' },
        { key => 'membership', name => 'Multi-Site Membership System', owner => 'CSC', description => 'Set up recurring billing, regional pricing, payment gateways, and coins.', route => '/membership' },
        { key => '3d', name => '3D Printing & Custom Fabrication', owner => '3D', description => 'Order 3D prints, upload design models, and track build queues.', route => '/3d' },
        { key => 'cloud_files', name => 'Cloud files', owner => 'CSC', description => 'Shared Nextcloud files for one site. Price is per site per month.', route => '/membership/hosting_signup', monthly_cost => 8.00 },
        { key => 'cloud_calendar', name => 'Cloud calendar', owner => 'CSC', description => 'Nextcloud calendar for one site. Already installed. Price is per site per month.', route => '/membership/hosting_signup', monthly_cost => 3.00 },
        { key => 'cloud_contacts', name => 'Cloud contacts', owner => 'CSC', description => 'Nextcloud contacts for one site. Already installed. Price is per site per month.', route => '/membership/hosting_signup', monthly_cost => 3.00 },
        { key => 'cloud_talk', name => 'Cloud talk', owner => 'CSC', description => 'Nextcloud Talk. Installed. Heavy on CPU and RAM. Price is per site per month.', route => '/membership/hosting_signup', monthly_cost => 15.00 },
        { key => 'cloud_library', name => 'Cloud library', owner => 'CSC', description => 'Shared document library. No Library app is installed. Price is per site per month.', route => '/membership/hosting_signup', monthly_cost => 5.00 },
    );
}

sub _addon_to_hash {
    my ( $self, $addon ) = @_;
    return unless $addon;
    if ( ref($addon) eq 'HASH' ) {
        return $addon;
    }
    return {
        key          => $addon->get_column('key'),
        name         => $addon->get_column('name'),
        owner        => $addon->get_column('owner'),
        description  => $addon->get_column('description'),
        route        => $addon->get_column('route'),
        monthly_cost => $addon->get_column('monthly_cost'),
        is_active    => $addon->get_column('is_active'),
    };
}

sub edit_addon :Path('/admin/site_modules/edit_addon') :Args(0) {
    my ($self, $c) = @_;

    my $key = $c->req->param('key') || '';
    unless ($key) {
        $c->flash->{error_msg} = "No module key specified.";
        $c->res->redirect($c->uri_for('/membership/addons'));
        return $c->detach;
    }

    $self->_ensure_system_modules_table($c);

    my $addon_row;
    try {
        $addon_row = $c->model('DBEncy')->resultset('SystemModule')->find($key);
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'edit_addon',
            "Failed to load SystemModule: $_");
    };

    my $addon = $self->_addon_to_hash($addon_row);
    unless ($addon) {
        my ($found) = grep { $_->{key} eq $key } $self->_default_addon_catalog();
        if ($found) {
            $addon = { %$found, monthly_cost => ($found->{monthly_cost} // 0), is_active => 1, catalog_source => 'builtin' };
        }
    } else {
        $addon->{catalog_source} = 'database';
    }

    my @sitenames;
    try {
        @sitenames = $c->model('DBEncy')->resultset('Site')
            ->search({}, { columns => ['name'], order_by => 'name' })
            ->get_column('name')->all;
    } catch {
        @sitenames = ($c->stash->{SiteName} || $c->session->{SiteName} || 'CSC');
    };

    my $edit_site = $c->req->param('sitename')
        || $c->stash->{SiteName}
        || $c->session->{SiteName}
        || 'CSC';

    my $site_module;
    try {
        $site_module = $c->model('DBEncy')->resultset('SiteModule')->search({
            sitename    => $edit_site,
            module_name => $key,
        }, { rows => 1 })->single;
    } catch { };

    if ($c->req->method eq 'POST') {
        my $name         = $c->req->param('name') || '';
        my $owner        = $c->req->param('owner') || '';
        my $description  = $c->req->param('description') || '';
        my $route        = $c->req->param('route') || '';
        my $monthly_cost = $c->req->param('monthly_cost') || 0;
        my $is_active    = $c->req->param('is_active') ? 1 : 0;
        my $site_enabled = $c->req->param('site_enabled') ? 1 : 0;
        my $min_role     = $c->req->param('min_role') || 'member';
        my $posted_site  = $c->req->param('sitename') || '';
        $edit_site       = $posted_site || $edit_site;

        if ($site_enabled) {
            my $canon = $self->_core_site_name($posted_site);
            unless ($self->_is_csc_admin($c) && $posted_site && $canon) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'edit_addon',
                    "Refused enable key=$key sitename=$posted_site — CSC admin must name 3d, CSC, or Shanta");
                $c->flash->{error_msg} = 'Only a CSC admin can enable an add-on, and the target SiteName must be posted (3d, CSC, or Shanta). The session site is not the target.';
                $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
                return $c->detach;
            }
            $edit_site = $canon;
        }

        my $saved_ok = 0;
        try {
            $c->model('DBEncy')->resultset('SystemModule')->update_or_create(
                {
                    key          => $key,
                    name         => $name,
                    owner        => $owner,
                    description  => $description,
                    route        => $route,
                    monthly_cost => $monthly_cost,
                    is_active    => $is_active,
                },
                { key_cols => ['key'] }
            );
            $c->model('DBEncy')->resultset('SiteModule')->update_or_create(
                {
                    sitename    => $edit_site,
                    module_name => $key,
                    enabled     => $site_enabled,
                    min_role    => $min_role,
                },
                { key => 'site_module_unique' }
            );
            $saved_ok = 1;
        } catch {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'edit_addon',
                "Failed to save addon: $_");
            $c->stash->{error_msg} = "Failed to save addon: $_";
        };
        # Redirect/detach OUTSIDE try: detach throws catalyst_detach, which the
        # catch block above would otherwise log as a save failure (#2600).
        if ($saved_ok) {
            $c->flash->{success_msg} = "Add-on '$key' saved (catalog + site $edit_site).";
            $c->res->redirect($c->uri_for('/membership/addons'));
            return $c->detach;
        }
    }

    unless ($addon) {
        $c->stash(
            error_msg => "Unknown add-on key '$key'. Add it under Module Access Control or choose a key from the catalog list.",
            template  => 'admin/site_modules/edit_addon.tt',
        );
        $c->forward($c->view('TT'));
        return;
    }

    $c->stash(
        addon         => $addon,
        sitenames     => \@sitenames,
        edit_site     => $edit_site,
        site_enabled  => $site_module ? ($site_module->enabled ? 1 : 0) : 0,
        site_min_role => $site_module ? ($site_module->min_role || 'member') : 'member',
        template      => 'admin/site_modules/edit_addon.tt',
    );
    $c->forward($c->view('TT'));
}

sub _is_csc_admin {
    my ($self, $c) = @_;
    my $site = uc($c->stash->{SiteName} || $c->session->{SiteName} || '');
    return 0 unless $site eq 'CSC';
    return 1 if $c->stash->{is_admin} || $c->session->{is_admin};
    my $roles = $c->session->{roles} || [];
    if (ref $roles eq 'ARRAY') {
        return 1 if grep { lc($_) eq 'admin' } @$roles;
    } elsif ($roles && lc($roles) =~ /\badmin\b/) {
        return 1;
    }
    return 0;
}

# Same core-site list MailInvoiceStock uses. Other sites are not enabled here.
sub _core_site_name {
    my ($self, $name) = @_;
    my %canon = ( '3d' => '3d', csc => 'CSC', shanta => 'Shanta' );
    return $canon{ lc($name // '') } || '';
}

sub _enable_module_name {
    my ($self, $key) = @_;
    $key = lc($key // '');
    return '3d'         if $key eq '3d' || $key eq 'printing_3d';
    return 'planning'   if $key eq 'planning' || $key eq 'ai';
    return 'workshops'  if $key eq 'workshops' || $key eq 'workshop';
    return 'accounting' if $key eq 'accounting';
    return $key;
}

sub _module_aliases {
    my ($self, $key) = @_;
    my $write = $self->_enable_module_name($key);
    my %extra = (
        '3d'        => [qw(3d printing_3d)],
        planning    => [qw(planning ai)],
        workshops   => [qw(workshops workshop)],
        accounting  => [qw(accounting Accounting)],
    );
    return @{ $extra{$write} || [$write] };
}

sub _feature_label {
    my ($self, $key) = @_;
    my $write = $self->_enable_module_name($key);
    for my $row ($self->_default_addon_catalog()) {
        return $row->{name} if $row->{key} eq $write;
    }
    return $write;
}

sub _addon_enabled {
    my ($self, $c, $canon, $key) = @_;
    my @aliases = $self->_module_aliases($key);
    my $rs = $c->model('DBEncy')->resultset('SiteModule')->search({
        module_name => { -in => \@aliases },
        enabled     => 1,
    });
    while (my $row = $rs->next) {
        return 1 if lc($row->sitename) eq lc($canon);
    }
    return 0;
}

# Cloud apps are a request for a group on the existing Nextcloud, not a
# Comserv module. Any hosted site may ask. Prices are per site per month.
sub _cloud_apps {
    return {
        cloud_files    => { label => 'Files',    price => '8.00',  installed => 1, hint => 'Shared files. Already installed.' },
        cloud_calendar => { label => 'Calendar', price => '3.00',  installed => 1, hint => 'Site calendar. Already installed.' },
        cloud_contacts => { label => 'Contacts', price => '3.00',  installed => 1, hint => 'Site contacts. Already installed.' },
        cloud_talk     => { label => 'Talk',     price => '15.00', installed => 1, hint => 'Installed. Heavy on CPU and RAM.' },
        cloud_library  => { label => 'Library',  price => '5.00',  installed => 0, hint => 'No Library app is installed.' },
    };
}

sub _cloud_app {
    my ($self, $key) = @_;
    return unless defined $key && $key ne '';
    my $apps = $self->_cloud_apps;
    return $apps->{lc $key};
}

# Saved price wins. The number in _cloud_apps is only the first-open default.
sub _priced_cloud_app {
    my ($self, $c, $key) = @_;
    my $app = $self->_cloud_app($key);
    return unless $app;
    my $price = $app->{price};
    eval {
        my $row = $c->model('DBEncy')->resultset('SystemModule')->find(lc $key);
        $price = $row->monthly_cost if $row && defined $row->monthly_cost && $row->monthly_cost ne '';
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_priced_cloud_app',
            "Could not read system_modules price for $key: $@");
    }
    $price = sprintf('%.2f', $price) if defined $price && $price =~ /\A[0-9]+(?:\.[0-9]+)?\z/;
    return { %$app, price => $price };
}

sub _cloud_offers {
    my ($self, $c) = @_;
    my @out;
    for my $key (qw(cloud_files cloud_calendar cloud_contacts cloud_talk cloud_library)) {
        my $app = $self->_priced_cloud_app($c, $key);
        next unless $app;
        my $show = $app->{price};
        $show =~ s/\.00\z//;
        push @out, {
            key   => $key,
            label => $app->{label},
            price => $show,
            hint  => $app->{hint},
        };
    }
    return \@out;
}

sub _cloud_request_sitename {
    my ($self, $c, $posted_site, $key) = @_;
    return '' if $posted_site !~ /\A[A-Za-z0-9_-]{1,40}\z/;
    my @accounts = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search({
        requested_addons => { '!=' => '' },
    })->all;
    for my $acct (@accounts) {
        next unless lc($acct->sitename) eq lc($posted_site);
        my $raw = lc($acct->requested_addons || '');
        return $acct->sitename if grep { $_ eq lc($key) } split(/\s*,\s*/, $raw);
    }
    return '';
}

sub _open_cloud_manual_todo {
    my ($self, $c, $acct, $key, $app) = @_;
    my @t = localtime;
    my $now = sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
    my $domain = $acct ? ($acct->domain || '') : '';
    my $host = $domain ne '' ? "cloud.$domain" : 'cloud.<set the hosting domain first>';
    my $ready = $app->{hint} || ($app->{installed}
        ? 'App is already installed. Limit it to this site group.'
        : 'App is not installed. Do not invent one on approve.');
    my $site = $acct ? $acct->sitename : '';
    my $desc = "Cloud request approved for $site. Approval does not create the hostname or the group.\n\n"
        . "App: $app->{label} ($key) \$$app->{price}/month per site, not per user.\n"
        . "$ready\n"
        . "Hosting domain: " . ($domain ne '' ? $domain : 'not set') . "\n"
        . "Proposed view: $host\n\n"
        . "Manual steps this app cannot do:\n"
        . "1. Add $host as another public hostname on the existing Cloudflare tunnel named cloud, service http://app:80. The Comserv token cannot write tunnels.\n"
        . "2. On the VM, as www-data, add $host to trusted_domains. Do not set overwritehost to the CSC hostname.\n"
        . "3. Create a Nextcloud group for $site. This app cannot create groups.\n"
        . "4. Create the site owner on the dashboard Create user form and put them in that group. Approval does not create this user. The group must already exist.\n"
        . "5. Make that owner a subadmin of that group only. That step is still on the VM.\n"
        . "6. The owner creates an app password in their own Nextcloud settings and stores it on the Comserv dashboard. Do not replace the CSC admin app password.\n"
        . "7. After that, the owner maintains their users. Installing apps stays with CSC.\n\n"
        . "Queue: /admin/site_modules/approval_queue\n"
        . "Dashboard: /admin/infrastructure/nextcloud\n"
        . "Runbook: /Documentation/NextcloudSetup\n";
    # user_id is a foreign key to users.id. 0 is not a user, so the insert
    # fails and the approval queue looks empty. Use the admin who clicked Approve.
    my $poster = $c->session->{username} || '';
    my $poster_row = $poster ne ''
        ? $c->model('DBEncy')->resultset('User')->search({ username => $poster }, { rows => 1 })->single
        : undef;
    unless ($poster_row && $poster_row->id) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'approve_addon',
            "Cloud todo not created for $site/$key: no users row for session user");
        return 0;
    }
    my $todo = $c->model('DBEncy')->resultset('Todo')->create({
        sitename           => 'CSC',
        subject            => "Cloud manual steps: $site $app->{label}",
        description        => $desc,
        status             => 1,
        priority           => 2,
        share              => 0,
        project_code       => 'NEXTCLOUD',
        project_id         => 315,
        username_of_poster => $poster,
        group_of_poster    => 'admin',
        last_mod_by        => $poster,
        parent_todo        => '',
        reporter           => $poster,
        company_code       => 'CSC',
        owner              => $poster,
        developer          => $poster,
        estimated_man_hours => 0,
        user_id            => $poster_row->id,
        start_date         => $now,
        due_date           => $now,
        last_mod_date      => $now,
        date_time_posted   => $now,
    });
    return $todo ? $todo->id : 0;
}

sub _pending_addon_requests {
    my ($self, $c) = @_;
    my @pending;
    my @accounts = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search(
        { requested_addons => { '!=' => '' } },
        { order_by => 'sitename' },
    )->all;
    for my $acct (@accounts) {
        my $raw = $acct->requested_addons || '';
        next if $raw =~ /^\s*$/;
        my $canon = $self->_core_site_name($acct->sitename);
        my $subscriber = $acct->created_by || $acct->contact_email || '';
        my $when = $acct->updated_at || $acct->created_at || '';
        for my $key (split /\s*,\s*/, $raw) {
            $key =~ s/^\s+|\s+$//g;
            next unless length $key;
            $key = lc $key;
            my $cloud = $self->_priced_cloud_app($c, $key);
            my $queue_site = $cloud ? $acct->sitename : $canon;
            next unless $queue_site;
            next if $self->_addon_enabled($c, $queue_site, $key);
            my $feature = $cloud
                ? "$cloud->{label} (\$$cloud->{price}/month)"
                : $self->_feature_label($key);
            push @pending, {
                sitename    => $queue_site,
                module_name => $key,
                feature     => $feature,
                subscriber  => $subscriber,
                when        => "$when",
            };
        }
    }
    return @pending;
}

sub approval_queue :Path('/admin/site_modules/approval_queue') :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_is_csc_admin($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'approval_queue',
            'Refused approval queue — not a CSC admin');
        $c->flash->{error_msg} = 'The add-on approval queue is only for a CSC admin on the CSC site.';
        $c->res->redirect($c->uri_for('/admin/site_modules'));
        return $c->detach;
    }

    my @pending;
    my $error = '';
    try {
        @pending = $self->_pending_addon_requests($c);
    } catch {
        $error = "$_";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'approval_queue',
            "Failed to load approval queue: $_");
    };

    $c->stash(
        pending    => \@pending,
        error_msg  => $error,
        template   => 'admin/site_modules/approval_queue.tt',
    );
    $c->forward($c->view('TT'));
}

sub approve_addon :Path('/admin/site_modules/approve_addon') :Args(0) {
    my ($self, $c) = @_;

    unless ($c->req->method eq 'POST' && $self->_is_csc_admin($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'approve_addon',
            'Refused addon approve — CSC admin POST required');
        $c->flash->{error_msg} = 'Only a CSC admin can approve an add-on.';
        $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
        return $c->detach;
    }

    my $posted_site = $c->req->body_parameters->{sitename} || '';
    my $posted_mod  = lc($c->req->body_parameters->{module_name} || '');
    my $cloud       = $self->_priced_cloud_app($c, $posted_mod);
    my $canon;
    if ($cloud) {
        $canon = $self->_cloud_request_sitename($c, $posted_site, $posted_mod);
        unless ($canon) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'approve_addon',
                "Refused cloud approve sitename=$posted_site module=$posted_mod — no matching request");
            $c->flash->{error_msg} = 'No cloud request from that site for this app.';
            $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
            return $c->detach;
        }
    } else {
        $canon = $self->_core_site_name($posted_site);
        unless ($canon && $posted_mod) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'approve_addon',
                "Refused approve sitename=$posted_site module=$posted_mod — name a core site and a module");
            $c->flash->{error_msg} = 'Name the target SiteName (3d, CSC, or Shanta) and the add-on. Other sites are not enabled from this queue.';
            $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
            return $c->detach;
        }
    }

    my $acct;
    my $lookup_failed = 0;
    try {
        my @accounts = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search(
            { requested_addons => { '!=' => '' } },
        )->all;
        for my $row (@accounts) {
            if (lc($row->sitename) eq lc($canon)) {
                $acct = $row;
                last;
            }
        }
    } catch {
        $lookup_failed = 1;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'approve_addon',
            "Hosting account lookup failed: $_");
    };
    if ($lookup_failed) {
        $c->flash->{error_msg} = 'Could not read the subscribe list.';
        $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
        return $c->detach;
    }

    my %wanted;
    if ($acct) {
        $wanted{lc $_} = 1 for grep { length } map { s/^\s+|\s+$//gr } split /\s*,\s*/, ($acct->requested_addons || '');
    }
    my $requested = 0;
    for my $alias ($self->_module_aliases($posted_mod)) {
        $requested = 1 if $wanted{lc $alias};
    }
    unless ($acct && $requested) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'approve_addon',
            "Refused approve $canon/$posted_mod — not on requested_addons");
        $c->flash->{error_msg} = "No subscribe request for $posted_mod on $canon.";
        $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
        return $c->detach;
    }

    my $write_name = $self->_enable_module_name($posted_mod);
    my $saved = 0;
    try {
        $c->model('DBEncy')->resultset('SiteModule')->update_or_create(
            {
                sitename    => $canon,
                module_name => $write_name,
                enabled     => 1,
            },
            { key => 'site_module_unique' }
        );
        $saved = 1;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'approve_addon',
            "Enabled $write_name for $canon (requested $posted_mod) by "
            . ($c->session->{username} || 'unknown'));
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'approve_addon',
            "Enable failed for $canon/$write_name: $_");
        $c->flash->{error_msg} = "Could not enable $write_name for $canon.";
    };
    if ($saved) {
        if ($cloud) {
            my $member = { ok => 0, summary => 'Site owner was not used. No login was invented.' };
            try {
                $member = $self->_cloud_owner_status($c, $canon, $acct);
            } catch {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'approve_addon',
                    "Cloud owner lookup failed for $canon/$posted_mod: $_");
                $member = { ok => 0, summary => 'Site owner was not used. Check the log. No login was invented.' };
            };
            my $who = $member->{summary} || 'Site owner was not used.';
            $who .= ' ' . $member->{cloud_note} if $member->{cloud_note};
            $c->flash->{success_msg} = "Accepted $posted_mod for $canon. $who";
            $c->res->redirect($c->uri_for('/admin/site_modules/cloud_queue', { sitename => $canon }));
            return $c->detach;
        } else {
            $c->flash->{success_msg} = "Enabled $write_name for $canon. Subscription was not treated as access until this approve.";
        }
    }
    $c->res->redirect($c->uri_for('/admin/site_modules/approval_queue'));
    return $c->detach;
}

# The place CSC admin goes after a cloud approve. Not the same approval screen,
# and not a buried todo. Uses the sitename owner's existing login. Does not invent one.
sub cloud_queue :Path('/admin/site_modules/cloud_queue') :Args(0) {
    my ($self, $c) = @_;
    unless ($self->_is_csc_admin($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'cloud_queue',
            'Refused cloud work queue — not a CSC admin');
        $c->flash->{error_msg} = 'The cloud work queue is only for a CSC admin on the CSC site.';
        $c->res->redirect($c->uri_for('/admin/site_modules'));
        return $c->detach;
    }
    my $focus = $c->req->param('sitename') || '';
    my @rows;
    my $error = '';
    try {
        @rows = $self->_cloud_work_rows($c, $focus);
    } catch {
        $error = 'Could not build the cloud work queue.';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'cloud_queue', "$_");
    };
    $c->stash(
        template  => 'admin/site_modules/cloud_queue.tt',
        rows      => \@rows,
        focus     => $focus,
        error_msg => $error,
    );
}

sub _cloud_work_rows {
    my ($self, $c, $focus) = @_;
    my $schema = $c->model('DBEncy');
    my @mods = $schema->resultset('SiteModule')->search(
        { enabled => 1, module_name => { -in => [qw(cloud_files cloud_calendar cloud_contacts cloud_talk cloud_library)] } },
        { order_by => [qw(sitename module_name)] }
    )->all;
    my %by_site;
    for my $mod (@mods) {
        my $site = $mod->sitename || next;
        push @{$by_site{$site}{apps}}, $mod->module_name;
    }
    my @rows;
    for my $site (sort keys %by_site) {
        my $acct = $schema->resultset('Accounting::HostingAccount')->search(
            { sitename => $site }, { rows => 1 }
        )->single;
        my $member = { ok => 0, summary => 'Site owner was not used. No login was invented.' };
        try {
            $member = $self->_cloud_owner_status($c, $site, $acct);
        } catch {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'cloud_queue',
                "Cloud owner lookup failed for $site: $_");
            $member = { ok => 0, summary => 'Site owner was not used. Check the log. No login was invented.' };
        };
        my $domain = $acct && $acct->domain ? $acct->domain : '';
        my $host = $domain ne '' ? "cloud.$domain" : '';
        my @done;
        my @needed;
        for my $key (@{$by_site{$site}{apps}}) {
            my $app = $self->_priced_cloud_app($c, $key);
            push @done, ($app ? $app->{label} : $key) . ' is enabled for this site in this app.';
        }
        if ($member->{ok}) {
            push @done, $member->{summary};
            if ($member->{cloud_ok}) {
                push @done, $member->{cloud_note} if $member->{cloud_note};
            } elsif ($member->{cloud_note}) {
                push @needed, $member->{cloud_note};
            }
        } else {
            push @needed, $member->{summary};
        }
        push @needed, $host
            ? "Hostname $host is not created by approval. It still has to be added on the existing Cloudflare tunnel."
            : 'Hosting domain is not set, so there is no cloud hostname yet.';
        push @needed, 'trusted_domains for that hostname is still a step on the VM.';
        push @rows, {
            sitename   => $site,
            focus      => ($focus && lc($focus) eq lc($site)) ? 1 : 0,
            email      => $member->{email} || '',
            username   => $member->{username} || '',
            user_id    => $member->{user_id} || 0,
            account_id => $acct ? $acct->id : 0,
            done       => \@done,
            needed     => \@needed,
        };
    }
    return @rows;
}

# Sitename owner is the Comserv2 user who administers that site. Username, email,
# and password are that users row. Do not invent a login and do not require the
# billing contact email to be a second account. The cloud trusts this app's
# admin client. That client can see the owner. It is not given the password:
# the password stays on the Comserv2 user. Shared login (todo #2829) is not called.
sub _cloud_owner_status {
    my ($self, $c, $site, $acct) = @_;
    my $schema = $c->model('DBEncy');
    my $site_obj = $schema->resultset('Site')->search({ name => $site }, { rows => 1 })->single;
    unless ($site_obj) {
        return { ok => 0, summary => "No site named $site. No login was invented." };
    }
    my @roles = $schema->resultset('UserSiteRole')->search({
        site_id => $site_obj->id,
        role    => { -in => [qw(admin site_admin)] },
    })->all;
    my @owners;
    for my $role (@roles) {
        my $candidate = $schema->resultset('User')->find($role->user_id) or next;
        my $name = $candidate->username || '';
        my $mail = $candidate->email || '';
        $name =~ s/^\s+|\s+$//g;
        $mail =~ s/^\s+|\s+$//g;
        next unless $name ne '' && $mail =~ /\A[^\s@]+@[^\s@]+\.[^\s@]+\z/;
        next unless defined $candidate->password && $candidate->password ne '';
        push @owners, $candidate;
    }
    unless (@owners) {
        return {
            ok      => 0,
            summary => "No cloud user was created. $site has no sitename owner in this app with a username, email, and password.",
        };
    }
    my $contact = $acct ? ($acct->contact_email || '') : '';
    $contact =~ s/^\s+|\s+$//g;
    my $user = $owners[0];
    if ($contact ne '') {
        for my $candidate (@owners) {
            if (lc($candidate->email || '') eq lc($contact)) {
                $user = $candidate;
                last;
            }
        }
    }
    my $username = $user->username;
    my $email = $user->email;
    $username =~ s/^\s+|\s+$//g;
    $email =~ s/^\s+|\s+$//g;
    unless (Comserv::Util::NextcloudAdmin::normalize_userid($username)) {
        return {
            ok       => 0,
            email    => $email,
            user_id  => $user->id,
            username => $username,
            summary  => "No cloud user was created. Owner username $username is not a cloud user id. It was not rewritten.",
        };
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'cloud_queue',
        "Using Comserv2 owner $username ($email) for $site. Password was not copied or reset.");

    my $cloud = { ok => 0, error => 'Could not ask the cloud.' };
    try {
        $cloud = Comserv::Util::NextcloudAdmin::user_detail($username);
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'cloud_queue',
            "Cloud owner check failed for $site/$username: $_");
    };
    my $note;
    my $cloud_ok = 0;
    if ($cloud->{ok}) {
        my $cloud_email = $cloud->{email} || '';
        if (lc($cloud_email) eq lc($email)) {
            $cloud_ok = 1;
            $note = "Cloud user $username is the site owner ($email). The cloud accepted this app's admin client.";
        } else {
            $note = "Cloud user $username exists, but its email is not the Comserv2 owner email. It was not changed.";
        }
    } elsif (($cloud->{error} || '') =~ /does not exist|not found/i) {
        $note = "Cloud user $username was not created. The password stays on the Comserv2 user. This app cannot set that same password on the cloud. Shared login (todo #2829) is what lets the cloud trust this app's login. It is not wired. No second password was invented.";
    } else {
        $note = 'The cloud did not answer the owner check. No user was created and no password was invented.';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'cloud_queue',
            "Cloud owner check for $site/$username: " . ($cloud->{error} || 'no detail'));
    }
    return {
        ok         => 1,
        cloud_ok   => $cloud_ok,
        user_id    => $user->id,
        email      => $email,
        username   => $username,
        summary    => "Site owner in this app is $username ($email), user #" . $user->id . '. Username, email, and password are that login. None were replaced.',
        cloud_note => $note,
    };
}

__PACKAGE__->meta->make_immutable;
1;
