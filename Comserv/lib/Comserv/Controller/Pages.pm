package Comserv::Controller::Pages;
use Moose;
use namespace::autoclean;
use Comserv::Util::Logging;
use Comserv::Util::SensitiveContentCheck;
use Comserv::Util::AdminAuth;

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

BEGIN { extends 'Catalyst::Controller'; }

# Display a page by page_code
sub view :Path('/page') :Args(1) {
    my ($self, $c, $page_code) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'view', "Viewing page: $page_code");

    my $resolved = $self->_resolve_public_page($c, $page_code, 'view');
    return unless $resolved;
    my ($page, $body, $title) = @$resolved;

    my $is_pub = (($page->page_type // '') eq 'newsletter_pub');
    my $is_newsletter = !$is_pub && (
        (($page->page_type // '') eq 'newsletter')
        || (($page->menu // '') eq 'newsletter')
    );

    my ($nl_meta, $nl_can_send) = (undef, 0);
    if ($is_newsletter) {
        my $nl = $c->controller('Newsletter');
        if ($nl) {
            $nl_meta     = $nl->_parse_newsletter_meta($page->keywords, $page->page_code, $page->title);
            $nl_can_send = $nl->_has_newsletter_admin_role($c) ? 1 : 0;
        }
    }

    $c->stash(
        page => $page,
        rendered_body => $body,
        page_title => $title,
        ScriptDisplayName => $is_newsletter ? 'Newsletter' : 'Page',
        is_newsletter => $is_newsletter,
        nl_meta => $nl_meta,
        nl_can_send => $nl_can_send,
        template => $is_newsletter ? 'pages/newsletter_view.tt' : 'pages/view.tt',
    );
}

# Print-friendly page view (no site nav/header/footer).
sub print_view :Path('/page/print') :Args(1) {
    my ($self, $c, $page_code) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'print_view', "Printing page: $page_code");

    my $resolved = $self->_resolve_public_page($c, $page_code, 'print_view');
    return unless $resolved;
    my ($page, $body, $title) = @$resolved;

    my $theme_name = 'default';
    eval {
        $theme_name = $c->model('ThemeConfig')->get_site_theme($c, $page->sitename) || 'default';
    };

    $c->stash(
        page             => $page,
        rendered_body    => $body,
        page_title       => $title,
        print_theme      => $theme_name,
        print_sitename   => $page->sitename,
        print_back_url   => $c->uri_for('/page', $page_code),
        print_autoprint  => ($c->req->param('autoprint') ? 1 : 0),
        no_wrapper       => 1,
        template         => 'pages/print.tt',
    );
}

# List pages for current site and user role
sub list :Path('/pages') :Args(0) {
    my ($self, $c) = @_;
    
    my $sitename = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    my $user_roles = $c->session->{roles} || 'public';
    my $menu = $c->request->params->{menu} || 'Main';
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'list', "Listing pages for site: $sitename, menu: $menu, roles: $user_roles");
    
    my $pages_by_site = {};
    my @accessible_pages = ();
    
    if ($sitename eq 'CSC') {
        # CSC sees all pages grouped by site
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'list', "CSC user - fetching all pages grouped by site");
        
        # Get all active pages for the specified menu
        my @all_pages = $c->model('DBEncy')->resultset('Page')->search(
            {
                menu => $menu,
                status => 'active'
            },
            {
                order_by => ['sitename', 'link_order']
            }
        );
        
        # Group pages by site and filter by access
        foreach my $page (@all_pages) {
            if ($self->_check_page_access($c, $page, $user_roles)) {
                my $page_sitename = $page->sitename;
                push @{$pages_by_site->{$page_sitename}}, $page;
            }
        }
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'list', 
            "CSC user - found pages for sites: " . join(', ', keys %$pages_by_site));
        
    } else {
        # Other sites see their own pages and pages shared with them
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'list', "Non-CSC user - fetching pages for site: $sitename (including shared pages)");
        
        my @pages = $c->model('DBEncy')->resultset('Page')->search(
            {
                '-or' => [
                    { sitename => $sitename },
                    { share_with => { 'like' => "%$sitename%" } },
                    { share_with => 'all' },
                ],
                menu => $menu,
                status => 'active'
            },
            {
                order_by => 'link_order'
            }
        );
        
        # Filter by user access
        @accessible_pages = grep { $self->_check_page_access($c, $_, $user_roles) } @pages;
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'list', 
            "Non-CSC user - found " . scalar(@accessible_pages) . " accessible pages");
    }
    
    $c->stash(
        pages => \@accessible_pages,
        pages_by_site => $pages_by_site,
        sitename => $sitename,
        menu => $menu,
        is_csc => ($sitename eq 'CSC'),
        page_title => 'Pages List',
        ScriptDisplayName => 'Pages',
        template => 'pages/list.tt'
    );
}

# Admin: Create new page
sub create :Path('/pages/create') :Args(0) {
    my ($self, $c) = @_;
    
    # Check admin access
    unless ($self->_check_admin_access($c)) {
        $c->response->status(403);
        $c->stash(error_msg => "Admin access required", template => 'error.tt');
        return;
    }
    
    my $current_sitename = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    
    if ($c->request->method eq 'POST') {
        my $params = $c->request->params;
        
        # Validate site access: non-CSC admins can only create pages for their own site
        if ($current_sitename ne 'CSC' && $params->{sitename} ne $current_sitename) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create', 
                "Non-CSC admin from site '$current_sitename' trying to create page for site '" . $params->{sitename} . "'");
            $c->stash(
                error_msg => "You can only create pages for your own site ($current_sitename)",
                form_data => $params
            );
        } else {
            # Create new page
            my $page_data = {
                sitename => $params->{sitename} || $current_sitename,
                menu => $params->{menu} || 'main',
                page_code => $params->{page_code},
                title => $params->{title},
                body => $params->{body},
                description => $params->{description},
                keywords => $params->{keywords},
                link_order => $params->{link_order} || 0,
                page_type => $self->_normalize_page_type($params->{page_type}),
                status => $params->{status} || 'active',
                roles => $params->{roles} || 'public',
                share_with => $params->{share_with} || '',
                created_by => $c->session->{username} || 'admin'
            };

            # Editors and developers may create pages but cannot publish.
            unless ($self->_user_has_role($c, 'admin')) {
                $page_data->{status} = 'draft';
            }
            
            # Nov 5 2026: shared with the AI draft path (create_page_record).
            my $res = $self->create_page_record($c, $page_data, {
                confirm_sensitive_warnings => ($params->{confirm_sensitive_warnings} ? 1 : 0),
            });
            if ($res->{success}) {
                my $msg = 'Page created successfully';
                if ($res->{sensitive_check} && $res->{sensitive_check}{ai_notice}) {
                    $msg .= ' (' . $res->{sensitive_check}{ai_notice} . ')';
                }
                $c->flash->{success_message} = $msg;
                $c->response->redirect($c->uri_for('/page', $res->{page}->page_code));
            } else {
                $c->stash(
                    error_msg       => $res->{error},
                    sensitive_check => $res->{sensitive_check},
                    form_data       => $params,
                );
            }
        }
    }
    
    # Get available sites for CSC admins
    my $available_sites = [];
    if ($current_sitename eq 'CSC') {
        # CSC can create pages for any site
        my $sites = $c->model('Site')->get_all_sites($c);
        $available_sites = [map { $_->name } @$sites] if $sites;
    } else {
        # Other admins can only create pages for their own site
        $available_sites = [$current_sitename];
    }
    
    $c->stash(
        available_sites => $available_sites,
        current_sitename => $current_sitename,
        is_csc => ($current_sitename eq 'CSC'),
        template => 'pages/create.tt'
    );
}

# ------------------------------------------------------------------
# Shared page create (Nov 5 2026). Used by /pages/create and the AI draft
# path so every page is made the same way (DBIx::Class, duplicate check,
# logging). Returns { success, page } or { success => 0, error, exists }.
# ------------------------------------------------------------------
sub _normalize_page_type {
    my ($self, $type) = @_;
    return $type if defined $type && $type =~ /^(?:standard|documentation|feature_guide)$/;
    return 'standard';
}

sub create_page_record {
    my ($self, $c, $data, $opts) = @_;
    $opts ||= {};
    for my $f (qw(sitename page_code title)) {
        return { success => 0, error => "Missing $f" } unless defined $data->{$f} && $data->{$f} =~ /\S/;
    }
    my %row = %$data;
    $row{page_type} = $self->_normalize_page_type($row{page_type}) if exists $row{page_type};
    delete $row{submenu} unless $self->ensure_page_submenu_column($c);
    my $rs = $c->model('DBEncy')->resultset('Page');
    my $exists = $rs->search({ sitename => $row{sitename}, page_code => $row{page_code} }, { rows => 1 })->single;
    return { success => 0, exists => 1,
             error => "Page code '$row{page_code}' already exists for site '$row{sitename}'." } if $exists;

    my $check = Comserv::Util::SensitiveContentCheck->check(
        $c,
        sitename => $row{sitename},
        fields   => {
            title       => $row{title},
            body        => $row{body},
            description => $row{description},
            keywords    => $row{keywords},
        },
        skip_ai  => ($opts->{skip_ai} ? 1 : 0),
        ($opts->{ai_runner} ? (ai_runner => $opts->{ai_runner}) : ()),
    );
    my ($can_save, $check_err) = Comserv::Util::SensitiveContentCheck->can_save(
        $check, $opts->{confirm_sensitive_warnings}
    );
    if (!$can_save) {
        return {
            success            => 0,
            blocked            => $check->{blocked} ? 1 : 0,
            needs_confirmation => (!$check->{blocked} && $check->{has_warnings}) ? 1 : 0,
            sensitive_check    => $check,
            error              => $check_err,
        };
    }

    my $page = eval { $rs->create(\%row) };
    if ($@ || !$page) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_page_record', "Error creating page: $@");
        return { success => 0, error => "Error creating page: $@", sensitive_check => $check };
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_page_record',
        'Page created: ' . $page->page_code . ' status=' . ($page->status // ''));
    return { success => 1, page => $page, sensitive_check => $check };
}

sub update_page_record {
    my ($self, $c, $page, $data, $opts) = @_;
    $opts ||= {};
    return { success => 0, error => 'Missing page record' } unless $page;
    my %row = %$data;
    $row{page_type} = $self->_normalize_page_type($row{page_type}) if exists $row{page_type};
    delete $row{submenu} unless $self->ensure_page_submenu_column($c);

    my $target_site = exists $row{sitename}  ? $row{sitename}  : $page->sitename;
    my $target_code = exists $row{page_code} ? $row{page_code} : $page->page_code;
    my $rs = $c->model('DBEncy')->resultset('Page');
    my $duplicate = $rs->search(
        {
            sitename  => $target_site,
            page_code => $target_code,
            id        => { '!=' => $page->id },
        },
        { rows => 1 }
    )->single;
    return { success => 0, exists => 1,
             error => "Page code '$target_code' already exists for site '$target_site'." } if $duplicate;

    my $check = Comserv::Util::SensitiveContentCheck->check(
        $c,
        sitename => $target_site,
        fields   => {
            title       => (exists $row{title}       ? $row{title}       : $page->title),
            body        => (exists $row{body}        ? $row{body}        : $page->body),
            description => (exists $row{description} ? $row{description} : $page->description),
            keywords    => (exists $row{keywords}    ? $row{keywords}    : $page->keywords),
        },
        skip_ai  => ($opts->{skip_ai} ? 1 : 0),
        ($opts->{ai_runner} ? (ai_runner => $opts->{ai_runner}) : ()),
    );
    my ($can_save, $check_err) = Comserv::Util::SensitiveContentCheck->can_save(
        $check, $opts->{confirm_sensitive_warnings}
    );
    if (!$can_save) {
        return {
            success            => 0,
            blocked            => $check->{blocked} ? 1 : 0,
            needs_confirmation => (!$check->{blocked} && $check->{has_warnings}) ? 1 : 0,
            sensitive_check    => $check,
            error              => $check_err,
        };
    }

    eval { $page->update(\%row) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_page_record', "Error updating page: $@");
        return { success => 0, error => "Error updating page: $@", sensitive_check => $check };
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_page_record',
        'Page updated: ' . $page->page_code . ' status=' . ($page->status // ''));
    return { success => 1, page => $page, sensitive_check => $check };
}

# ------------------------------------------------------------------
# AI help for the editor (phases 1-4). JSON only. Same rights as
# /pages/create and /pages/edit: admin, developer, or editor, and non-CSC users only
# for their own site. AI output is a preview; only ai_draft saves, and always
# as a NEW page with status 'draft' (never overwrites an existing page).
# Non-admins cannot publish (create POST is forced to draft; edit POST keeps the page's current status unless the user is an admin).
# ------------------------------------------------------------------
sub _ai_json {
    my ($self, $c, $data, $status) = @_;
    $c->response->status($status) if $status;
    $c->stash(json => $data);
    $c->forward('View::JSON');
}

sub _ai_guard {
    my ($self, $c, $sitename) = @_;
    unless ($self->_check_admin_access($c)) {
        $self->_ai_json($c, { success => 0, error => 'Page edit rights required' }, 403);
        return;
    }
    unless (($c->request->method // '') eq 'POST') {
        $self->_ai_json($c, { success => 0, error => 'POST required' }, 405);
        return;
    }
    my $current = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    my $site = (defined $sitename && $sitename =~ /\S/) ? $sitename : $current;
    if ($current ne 'CSC' && $site ne $current) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'ai_guard',
            "Non-CSC admin from site '$current' tried AI page help for site '$site'");
        $self->_ai_json($c, { success => 0, error => "You can only work on pages for your own site ($current)" }, 403);
        return;
    }
    return $site;
}

sub _page_assist {
    my ($self, $c) = @_;
    require Comserv::Model::AI2::PageAssist;
    my $m = eval { $c->model('AI2::PageAssist') };
    return ($m && ref $m) ? $m : Comserv::Model::AI2::PageAssist->new;
}

sub ai_assist :Path('/pages/ai_assist') :Args(0) {
    my ($self, $c) = @_;
    my $p = $c->request->params;
    defined(my $site = $self->_ai_guard($c, $p->{sitename})) or return;
    my $r = eval { $self->_page_assist($c)->assist($c, action => $p->{action}, text => $p->{text},
                   title => $p->{title}, notes => $p->{notes}, page_code => $p->{page_code}) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'ai_assist', "assist threw: $@");
        $r = { success => 0, error => 'AI assist failed' };
    }
    $self->_ai_json($c, $r);
}

sub ai_write :Path('/pages/ai_write') :Args(0) {
    my ($self, $c) = @_;
    my $p = $c->request->params;
    defined(my $site = $self->_ai_guard($c, $p->{sitename})) or return;
    my $r = eval { $self->_page_assist($c)->write_page($c, topic => $p->{topic}, notes => $p->{notes}, sitename => $site) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'ai_write', "write_page threw: $@");
        $r = { success => 0, error => 'AI writer failed' };
    }
    if ($r && $r->{success}) {
        my $l = eval { $self->_page_assist($c)->suggest_links($c, sitename => $site, text => $r->{page}{body}, title => $r->{page}{title}) };
        $r->{placement} = $l->{placement} if $l && $l->{success};
    }
    $self->_ai_json($c, $r);
}

sub ai_links :Path('/pages/ai_links') :Args(0) {
    my ($self, $c) = @_;
    my $p = $c->request->params;
    defined(my $site = $self->_ai_guard($c, $p->{sitename})) or return;
    my $r = eval { $self->_page_assist($c)->suggest_links($c, sitename => $site, text => $p->{text},
                   title => $p->{title}, page_code => $p->{page_code}) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'ai_links', "suggest_links threw: $@");
        $r = { success => 0, error => 'Link suggestions failed' };
    }
    $self->_ai_json($c, $r);
}

# Phase 4: save an AI-written page as a NEW draft through create_page_record.
sub ai_draft :Path('/pages/ai_draft') :Args(0) {
    my ($self, $c) = @_;
    my $p = $c->request->params;
    defined(my $site = $self->_ai_guard($c, $p->{sitename})) or return;
    require Comserv::Model::AI2::PageCreate;
    my $r = eval { Comserv::Model::AI2::PageCreate->new->save_draft($c, $self, { %$p, sitename => $site }) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'ai_draft', "save_draft threw: $@");
        $r = { success => 0, error => 'Draft save failed' };
    }
    $self->_ai_json($c, $r);
}

# Admin: Edit existing page
sub edit :Path('/pages/edit') :Args(1) {
    my ($self, $c, $page_code) = @_;
    
    # Check admin access
    unless ($self->_check_admin_access($c)) {
        $c->response->status(403);
        $c->stash(error_msg => "Admin access required", template => 'error.tt');
        return;
    }
    
    my $current_sitename = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    
    my $page = $c->model('DBEncy')->resultset('Page')->search(
        {
            sitename  => $current_sitename,
            page_code => $page_code,
        },
        { rows => 1 }
    )->single;

    if (!$page && $current_sitename eq 'CSC') {
        $page = $c->model('DBEncy')->resultset('Page')->search(
            { page_code => $page_code },
            { rows => 1 }
        )->single;
    }
    unless ($page) {
        $c->response->status(404);
        $c->stash(error_msg => "Page not found: $page_code", template => 'error.tt');
        return;
    }
    
    # Check if admin can edit this page: CSC can edit any page, others only their own site's pages
    if ($current_sitename ne 'CSC' && $page->sitename ne $current_sitename) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'edit', 
            "Non-CSC admin from site '$current_sitename' trying to edit page from site '" . $page->sitename . "'");
        $c->response->status(403);
        $c->stash(
            error_msg => "You can only edit pages from your own site ($current_sitename)",
            template => 'error.tt'
        );
        return;
    }
    
    if ($c->request->method eq 'POST') {
        my $params = $c->request->params;
        
        # Validate site change: non-CSC admins cannot change sitename to other sites
        if ($current_sitename ne 'CSC' && $params->{sitename} ne $current_sitename) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'edit', 
                "Non-CSC admin from site '$current_sitename' trying to change page site to '" . $params->{sitename} . "'");
            $c->stash(
                error_msg => "You can only assign pages to your own site ($current_sitename)",
                page => $page
            );
        } else {
            my $target_sitename = $params->{sitename};
            my $duplicate = $c->model('DBEncy')->resultset('Page')->search(
                {
                    sitename  => $target_sitename,
                    page_code => $page_code,
                    id        => { '!=' => $page->id },
                },
                { rows => 1 }
            )->single;

            if ($duplicate) {
                $c->stash(
                    error_msg => "Page code '$page_code' already exists for site '$target_sitename'.",
                    page => $page
                );
            } else {
                my $status = $params->{status};
                unless ($self->_user_has_role($c, 'admin')) {
                    $status = $page->status;
                }
            my $res = $self->update_page_record($c, $page, {
                sitename => $params->{sitename},
                menu => $params->{menu},
                title => $params->{title},
                body => $params->{body},
                description => $params->{description},
                keywords => $params->{keywords},
                link_order => $params->{link_order},
                ((($params->{page_type} // '') =~ /^(standard|documentation|feature_guide)$/) ? (page_type => $params->{page_type}) : ()),
                status => $status,
                roles => $params->{roles},
                share_with => $params->{share_with} || ''
            }, {
                confirm_sensitive_warnings => ($params->{confirm_sensitive_warnings} ? 1 : 0),
            });
            if ($res->{success}) {
                my $msg = 'Page updated successfully';
                if ($res->{sensitive_check} && $res->{sensitive_check}{ai_notice}) {
                    $msg .= ' (' . $res->{sensitive_check}{ai_notice} . ')';
                }
                $c->flash->{success_message} = $msg;
                $c->response->redirect($c->uri_for('/page', $page_code));
            } else {
                $c->stash(
                    error_msg       => $res->{error},
                    sensitive_check => $res->{sensitive_check},
                    form_data       => $params,
                    page            => $page,
                );
            }
            }
        }
    }
    
    # Get available sites for CSC admins
    my $available_sites = [];
    if ($current_sitename eq 'CSC') {
        # CSC can assign pages to any site
        my $sites = $c->model('Site')->get_all_sites($c);
        $available_sites = [map { $_->name } @$sites] if $sites;
    } else {
        # Other admins can only assign pages to their own site
        $available_sites = [$current_sitename];
    }
    
    $c->stash(
        page => $page,
        available_sites => $available_sites,
        current_sitename => $current_sitename,
        is_csc => ($current_sitename eq 'CSC'),
        template => 'pages/edit.tt'
    );
}

# Check if user can create/edit/AI-draft pages (editor or above).
sub _check_admin_access {
    my ($self, $c) = @_;
    my $allowed = ($self->_user_has_role($c, 'admin')
        || $self->_user_has_role($c, 'developer')
        || $self->_user_has_role($c, 'editor')) ? 1 : 0;
    # AF-12 phase 1 (todo #2982): log-only comparison with Util::RoleCheck. Returns $allowed unchanged.
    require Comserv::Util::RoleCheck;
    return Comserv::Util::RoleCheck::shadow($c, 'edit_pages', $allowed, 'Pages::_check_admin_access');
}

# Normalize session/stash roles to a lowercase list.
sub _user_role_list {
    my ($self, $c, $user_roles) = @_;

    $user_roles = $c->stash->{user_roles} if !defined $user_roles || $user_roles eq '';
    $user_roles = $c->session->{roles} if !defined $user_roles || $user_roles eq '';

    my @roles;
    if (ref($user_roles) eq 'ARRAY') {
        @roles = @$user_roles;
    }
    elsif (defined $user_roles && !ref($user_roles) && $user_roles ne '') {
        @roles = split /\s*,\s*/, $user_roles;
    }

    if ($c->session->{is_admin} || $c->stash->{is_admin}) {
        push @roles, 'admin' unless grep { lc($_) eq 'admin' } @roles;
    }

    return [ map { lc($_) } grep { defined $_ && $_ ne '' } @roles ];
}

sub _user_has_role {
    my ($self, $c, $required, $user_roles) = @_;
    return 0 unless defined $required && $required ne '';
    my $list = $self->_user_role_list($c, $user_roles);
    my $req_lc = lc($required);
    return 1 if grep { $_ eq $req_lc } @$list;
    return 0;
}

# Resolve a page for public view/print: returns [ $page, $body, $title ] or sets error and returns undef.
sub _resolve_public_page {
    my ($self, $c, $page_code, $log_action) = @_;
    $log_action //= 'view';

    my $sitename = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    my $user_roles = $c->stash->{user_roles} || $c->session->{roles} || 'public';

    my $page = $c->model('DBEncy')->resultset('Page')->search(
        {
            page_code => $page_code,
            -or => [
                { sitename => $sitename },
                \[ 'LOWER(sitename) = ?', lc($sitename) ],
            ],
        },
        { rows => 1 }
    )->single;

    if (!$page) {
        $page = $c->model('DBEncy')->resultset('Page')->search(
            {
                page_code => $page_code,
                '-or' => [
                    { sitename => 'CSC' },
                    { share_with => 'all' },
                    { share_with => { 'like' => "%$sitename%" } }
                ]
            },
            { rows => 1 }
        )->single;
    }

    unless ($page) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $log_action, "Page not found: $page_code");
        $c->response->status(404);
        $c->stash(
            error_msg => "Page not found: $page_code",
            template  => 'error.tt',
        );
        return;
    }

    my $is_shared = 0;
    if ($page->can('share_with') && $page->share_with) {
        my $shared_str = $page->share_with;
        if ($shared_str eq 'all' || grep { $_ eq $sitename } split(/\s*,\s*/, $shared_str)) {
            $is_shared = 1;
        }
    }

    my $page_site_lc   = lc( $page->sitename || '' );
    my $active_site_lc = lc($sitename);
    if ($active_site_lc ne 'csc' && $page_site_lc ne $active_site_lc && !$is_shared) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $log_action,
            "Site access denied: User from site '$sitename' trying to access page from site '" . $page->sitename . "'");
        $c->response->status(403);
        $c->stash(
            error_msg => "Access denied: Page belongs to a different site",
            template  => 'error.tt',
        );
        return;
    }

    unless ($self->_check_page_access($c, $page, $user_roles)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $log_action,
            "Role access denied to page: $page_code for roles: $user_roles");
        $c->response->status(403);
        $c->stash(
            error_msg => "Access denied to page: " . $page->title,
            template  => 'error.tt',
        );
        return;
    }

    my ($body, $title) = $self->_extract_page_body_and_title($page);
    return [ $page, $body, $title ];
}

sub _extract_page_body_and_title {
    my ($self, $page) = @_;

    my $body  = $page->body || '';
    my $title = $page->title;

    if ($body =~ m{<html}i) {
        if ($body =~ m{<title>(.*?)</title>}is) {
            my $extracted_title = $1;
            $extracted_title =~ s/<[^>]*>//g;
            $extracted_title =~ s/^\s+|\s+$//g;
            if ($extracted_title && (!$title || $title eq $page->page_code)) {
                $title = $extracted_title;
            }
        }

        if ($body =~ m{<body[^>]*>(.*?)</body>}is) {
            $body = $1;
        } else {
            $body =~ s{<html[^>]*>}{}gi;
            $body =~ s{</html>}{}gi;
            $body =~ s{<head[^>]*>.*?</head>}{}gis;
        }
    }

    return ($body, $title);
}

# Check if user has access to page based on roles
sub _check_page_access {
    my ($self, $c, $page, $user_roles) = @_;

    my $page_roles = $page->roles || 'public';
    return 1 if lc($page_roles) eq 'public';

    my $list = $self->_user_role_list($c, $user_roles);

    for my $req (split /\s*,\s*/, $page_roles) {
        next unless defined $req && $req ne '';
        return 1 if grep { $_ eq lc($req) } @$list;
    }

    return 0;
}

# Action to migrate legacy pages from Forager to Ency
sub migrate_pages :Path('/admin/migrate_pages') :Args(0) {
    my ($self, $c) = @_;
    
    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'migrate_pages')) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'migrate_pages',
            "Access denied for migrate_pages - username: " . ($c->session->{username} || 'none'));
        $c->flash->{error_msg} = "Access denied. Admin access required.";
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }
    
    my $action = $c->req->param('action') || 'preview';
    
    if ($action eq 'preview') {
        my $db_forager  = $c->model('DBForager');
        my $db_ency     = $c->model('DBEncy');
        my $current_site = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
        my $is_csc       = ($current_site eq 'CSC');

        # Fetch from Forager — status 0 = hidden, exclude those
        my %forager_search = (status => { '!=' => 0 });
        $forager_search{sitename} = $current_site unless $is_csc;

        my @all_pages = $db_forager->resultset('PageTb')->search(
            \%forager_search,
            { order_by => ['sitename', 'menu', { -asc => 'link_order' }] }
        )->all;

        # Split into already-imported and available
        my (@available, @already_imported, @missing_data);
        for my $p (@all_pages) {
            if (!$p->page_code || !$p->sitename || !$p->menu) {
                push @missing_data, $p;
                next;
            }
            my $exists = $db_ency->resultset('Page')->search({
                sitename  => $p->sitename,
                page_code => $p->page_code,
            }, { rows => 1 })->single;

            if ($exists) {
                push @already_imported, $p;
            } else {
                push @available, $p;
            }
        }

        # Get available sites and menus for the edit form
        my @site_names;
        eval {
            my $sites = $c->model('Site')->get_all_sites($c);
            @site_names = map { $_->name } @$sites if $sites && @$sites;
        };
        @site_names = ('CSC') unless @site_names;

        my @menu_options;
        eval {
            my @existing_menus = $db_ency->resultset('Page')->search(
                {}, { select => ['menu'], distinct => 1, order_by => 'menu' }
            )->all;
            @menu_options = map { $_->menu } @existing_menus;
        };
        push @menu_options, 'main', 'admin', 'footer', 'member'
            unless @menu_options;

        $c->stash(
            show_preview       => 1,
            is_csc             => $is_csc,
            site_names         => \@site_names,
            menu_options       => \@menu_options,
            preview_data       => {
                available        => \@available,
                already_imported => \@already_imported,
                missing_data     => \@missing_data,
            }
        );
    }
    elsif ($action eq 'migrate') {
        my $db_forager = $c->model('DBForager');
        my $db_ency = $c->model('DBEncy');
        
        my @selected_ids = $c->req->param('selected_pages');
        
        if (!@selected_ids) {
            $c->stash(error_msg => "No pages selected for migration.");
        }
        else {
            my $migrated_count = 0;
            my $skipped_count = 0;
            my $error_count = 0;
            my @migration_log;
            my @errors;
            
            for my $id (@selected_ids) {
                my $p = $db_forager->resultset('PageTb')->find($id);
                unless ($p) {
                    $error_count++;
                    push @errors, "Legacy record ID '$id' not found in Forager page_tb.";
                    next;
                }
                
                my $exists = $db_ency->resultset('Page')->search({
                    sitename  => $p->sitename || 'CSC',
                    page_code => $p->page_code,
                }, { rows => 1 })->single;
                if ($exists) {
                    $skipped_count++;
                    push @migration_log, "Skipped duplicate page code '" . $p->page_code . "' for site '" . ($p->sitename || 'CSC') . "'.";
                    next;
                }
                
                my $status_str = ($p->status && $p->status eq '1') ? 'active' : 'inactive';
                my $res = $self->create_page_record($c, {
                    sitename    => $p->sitename || 'CSC',
                    menu        => lc($p->menu || 'main'),
                    page_code   => $p->page_code,
                    title       => $p->app_title || $p->page_code,
                    body        => $p->body || '',
                    description => $p->description,
                    keywords    => $p->keywords,
                    link_order  => $p->link_order || 0,
                    status      => $status_str,
                    roles       => 'public',
                    created_by  => $p->username_of_poster || 'admin',
                }, {
                    # Bulk path: one Ollama call per page (up to 45s) would time out
                    # the request. Pattern checks still block secrets. Warnings on
                    # legacy copy are confirmed here so a contact email does not
                    # fail the import; a block still fails that page.
                    skip_ai => 1,
                    confirm_sensitive_warnings => 1,
                });
                if ($res->{success}) {
                    $migrated_count++;
                    push @migration_log, "Successfully migrated page '" . $p->page_code . "' (" . ($p->app_title || '') . ").";
                } else {
                    $error_count++;
                    push @errors, "Failed to migrate page '" . $p->page_code . "': " . ($res->{error} // 'unknown error');
                }
            }
            
            $c->stash(
                show_result => 1,
                migration_result => {
                    migrated_count => $migrated_count,
                    skipped_count => $skipped_count,
                    error_count => $error_count,
                    migration_log => \@migration_log,
                    errors => \@errors,
                }
            );
        }
    }
    
    $c->stash(
        template => 'admin/migrate_pages.tt',
        page_title => 'Migrate Legacy Pages',
        ScriptDisplayName => 'Admin',
    );
}

# Import a single Forager page with optional field overrides (Edit & Import)
sub import_single :Path('/admin/import_single') :Args(0) {
    my ($self, $c) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'migrate_pages')) {
        $c->response->status(403);
        $c->stash(json => { error => 'Access denied' });
        $c->forward('View::JSON');
        return;
    }

    my $record_id  = $c->req->param('record_id');
    my $db_forager = $c->model('DBForager');
    my $db_ency    = $c->model('DBEncy');

    my $p = $db_forager->resultset('PageTb')->find($record_id);
    unless ($p) {
        $c->flash->{error_msg} = "Page not found in Forager (id=$record_id).";
        $c->response->redirect($c->uri_for('/admin/migrate_pages'));
        return;
    }

    # Use submitted values, falling back to Forager source values
    my $sitename   = $c->req->param('sitename')   || $p->sitename   || 'CSC';
    my $menu       = $c->req->param('menu')        || $p->menu       || 'main';
    my $page_code  = $c->req->param('page_code')   || $p->page_code;
    my $title      = $c->req->param('title')       || $p->app_title  || $p->page_code;
    my $body       = $c->req->param('body')        // $p->body       // '';
    my $description= $c->req->param('description') // $p->description;
    my $keywords   = $c->req->param('keywords')    // $p->keywords;
    my $link_order = $c->req->param('link_order')  // $p->link_order // 0;
    my $status_raw = $c->req->param('status')      // $p->status     // '1';
    my $status     = ($status_raw eq '1' || $status_raw eq 'active') ? 'active' : 'inactive';
    my $roles      = $c->req->param('roles')       || 'public';

    unless ($page_code) {
        $c->flash->{error_msg} = "Page code is required.";
        $c->response->redirect($c->uri_for('/admin/migrate_pages'));
        return;
    }

    my $exists = $db_ency->resultset('Page')->search(
        { sitename => $sitename, page_code => $page_code },
        { rows => 1 }
    )->single;

    if ($exists) {
        $c->flash->{error_msg} = "Page '$page_code' already exists for site '$sitename'. Edit it at /admin/pages.";
        $c->response->redirect($c->uri_for('/admin/migrate_pages'));
        return;
    }

    my $res = $self->create_page_record($c, {
        sitename    => $sitename,
        menu        => lc($menu),
        page_code   => $page_code,
        title       => $title,
        body        => $body,
        description => $description,
        keywords    => $keywords,
        link_order  => $link_order,
        status      => $status,
        roles       => $roles,
        created_by  => $c->session->{username} || 'admin',
    }, {
        confirm_sensitive_warnings => ($c->req->param('confirm_sensitive_warnings') ? 1 : 0),
    });

    if (!$res->{success}) {
        $c->flash->{error_msg} = "Import failed: " . ($res->{error} // 'unknown error');
    } else {
        my $msg = "Page '$page_code' imported successfully.";
        if ($res->{sensitive_check} && $res->{sensitive_check}{ai_notice}) {
            $msg .= ' (' . $res->{sensitive_check}{ai_notice} . ')';
        }
        $c->flash->{success_msg} = $msg;
    }

    $c->response->redirect($c->uri_for('/admin/migrate_pages'));
}

# Toggle hide/unhide a Forager page_tb record (CSC admin only)
# Sets status=0 to hide, status=2 to unhide
sub hide_forager_page :Path('/admin/hide_forager_page') :Args(0) {
    my ($self, $c) = @_;

    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'migrate_pages')) {
        $c->flash->{error_msg} = "Access denied.";
        $c->response->redirect($c->uri_for('/admin/migrate_pages'));
        return;
    }

    # Only CSC can hide pages
    my $current_site = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    unless ($current_site eq 'CSC') {
        $c->flash->{error_msg} = "Only CSC admins can hide pages.";
        $c->response->redirect($c->uri_for('/admin/migrate_pages'));
        return;
    }

    my $record_id = $c->req->param('record_id');
    my $unhide    = $c->req->param('unhide') ? 1 : 0;

    eval {
        my $p = $c->model('DBForager')->resultset('PageTb')->find($record_id);
        if ($p) {
            $p->update({ status => $unhide ? '2' : '0' });
            $c->flash->{success_msg} = $unhide
                ? "Page restored to migration list."
                : "Page hidden from migration list.";
        } else {
            $c->flash->{error_msg} = "Page not found (id=$record_id).";
        }
    };
    $c->flash->{error_msg} = "Error: $@" if $@;

    $c->response->redirect($c->uri_for('/admin/migrate_pages'));
}

# Ensure page.submenu column exists (optional placement within a menu dropdown).
sub ensure_page_submenu_column {
    my ($self, $c) = @_;
    return 1 if $self->{_page_submenu_col};
    # DBIx::Class probe (no raw SQL): selecting the column fails if it is missing.
    $self->{_page_submenu_col} = eval {
        $c->model('DBEncy')->resultset('Page')->search({}, { columns => ['submenu'], rows => 1 })->first; 1;
    } ? 1 : 0;
    # Nov 5 2026 (phase 5): no runtime ALTER TABLE. The submenu column is
    # defined in Result/Page.pm; add it with the app's schema compare. Until
    # then submenu values are simply not saved (and we log it once).
    unless ($self->{_page_submenu_col}) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'ensure_page_submenu_column',
            'page.submenu column missing; run schema compare (Result/Page.pm) to add it')
            unless $self->{_page_submenu_warned}++;
    }
    return $self->{_page_submenu_col};
}

sub _load_enabled_modules_for_site {
    my ($self, $c, $sitename) = @_;
    my %enabled;
    eval {
        my @site_mods = $c->model('DBEncy')->resultset('SiteModule')->search(
            { -or => [
                { sitename => $sitename },
                \[ 'LOWER(sitename) = ?', lc($sitename) ],
            ] },
            { columns => [qw(module_name enabled)] }
        )->all;
        for my $row (@site_mods) {
            $enabled{ $row->module_name } = $row->enabled ? 1 : 0;
        }
        my $hosting = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search({
            -or => [
                { sitename => $sitename },
                \[ 'LOWER(sitename) = ?', lc($sitename) ],
            ],
        }, { rows => 1 })->single;
        if ($hosting && $hosting->requested_addons) {
            for my $a (split /\s*,\s*/, $hosting->requested_addons) {
                my $lc = lc($a);
                $enabled{$lc} = 1;
                $enabled{printing_3d} = $enabled{'3d'} = 1 if $lc eq 'printing_3d' || $lc eq '3d';
                $enabled{workshop} = $enabled{workshops} = 1 if $lc eq 'workshops' || $lc eq 'workshop';
                $enabled{brew} = 1 if $lc eq 'brew' || $lc eq 'brewhouse';
                if ($lc =~ /^(?:beekeeping|apiary|bmaster)$/) {
                    $enabled{beekeeping} = $enabled{apiary} = 1;
                }
            }
        }
    };
    return \%enabled;
}

sub _menu_placement_hint {
    my ($self, $menu) = @_;
    my %hints = (
        Main       => 'Main menu → Public Links section',
        Admin      => 'Admin menu → top-level links (and Admin Links submenu)',
        Member     => 'Member menu → Member Pages section',
        HelpDesk   => 'HelpDesk menu → HelpDesk Pages section',
        Hosted     => 'Hosted menu → Guides section',
        Weather    => 'Weather menu → pages section',
        Workshop   => 'Workshops menu',
        Planning   => 'Planning menu',
        ENCY       => 'Encyclopedia menu',
        Beekeeping => 'Beekeeping menu',
        Brew       => 'Brew menu',
        Shop       => 'Shop menu',
    );
    $hints{'3d'} = '3D Printing menu';
    return $hints{$menu} || ($menu . ' menu');
}

# Active top-level menus for a site (matches navigation TopDropList*.tt).
sub admin_menus_for_site {
    my ($self, $c, $sitename) = @_;
    $sitename ||= $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';

    my $nav = $c->controller('Navigation');
    return [] unless $nav;

    my $saved_site = $c->stash->{SiteName};
    my $saved_mods = $c->stash->{enabled_modules};
    $c->stash->{SiteName}       = $sitename;
    $c->stash->{enabled_modules} = $self->_load_enabled_modules_for_site($c, $sitename);

    my $catalog = $nav->can('nav_menu_catalog') ? $nav->nav_menu_catalog() : [];
    my @menus;
    for my $entry (@$catalog) {
        next if $entry->{legacy};
        next if $entry->{admin_only};    # admin form is admin-only; always offer Admin
        next unless $nav->_nav_menu_visible($c, $entry);
        push @menus, {
            menu      => $entry->{menu},
            label     => $entry->{label},
            category  => $entry->{category},
            placement => $self->_menu_placement_hint($entry->{menu}),
        };
    }
    push @menus, {
        menu      => 'Admin',
        label     => 'Admin',
        category  => 'Admin_links',
        placement => $self->_menu_placement_hint('Admin'),
    } unless grep { $_->{menu} eq 'Admin' } @menus;

    $c->stash->{SiteName}         = $saved_site;
    $c->stash->{enabled_modules}  = $saved_mods;

    return [ sort { lc($a->{label}) cmp lc($b->{label}) } @menus ];
}

sub admin_submenus_for_menu {
    my ($self, $c, $menu) = @_;
    my $nav = $c ? $c->controller('Navigation') : undef;
    my $mtc = ($nav && $nav->can('nav_menu_to_category')) ? $nav->nav_menu_to_category() : {};
    my $cat = $mtc->{$menu} // '';
    if ( $nav && $nav->can('get_submenus_for_category') && $c ) {
        my $site = $c->stash->{SiteName} || $c->session->{SiteName} || '';
        return $nav->get_submenus_for_category( $cat, $c, $site );
    }
    my $sub = ($nav && $nav->can('nav_submenu_catalog')) ? $nav->nav_submenu_catalog() : {};
    return $sub->{$cat} || [];
}

sub admin_page_form_extras {
    my ($self, $c, $sitename) = @_;
    $sitename ||= $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';

    my $theme_name = 'default';
    eval {
        $theme_name = $c->model('ThemeConfig')->get_site_theme($c, $sitename) || 'default';
    };

    my $icons_json = '[]';
    eval {
        my $path = $c->path_to('root', 'static', 'config', 'site_icons.json');
        if (-r $path) {
            open my $fh, '<:encoding(UTF-8)', $path or die $!;
            local $/;
            $icons_json = <$fh>;
            close $fh;
        }
    };

    require JSON::MaybeXS;
    my $json = JSON::MaybeXS->new->utf8(0);

    my %menus_by_site;
    for my $site (@{ $self->admin_available_sites($c) }) {
        $menus_by_site{$site} = $self->admin_menus_for_site($c, $site);
    }

    my $nav = $c->controller('Navigation');
    my $submenu_catalog  = ( $nav && $nav->can('build_submenu_catalog_for_site') )
        ? $nav->build_submenu_catalog_for_site( $c, $sitename ) : {};
    my $submenu_defaults = ($nav && $nav->can('nav_submenu_defaults')) ? $nav->nav_submenu_defaults() : {};
    my $menu_to_category = ($nav && $nav->can('nav_menu_to_category')) ? $nav->nav_menu_to_category() : {};

    return {
        page_editor_theme   => $theme_name,
        site_icons_json     => $icons_json,
        menus_by_site_json  => $json->encode(\%menus_by_site),
        submenu_catalog_json => $json->encode($submenu_catalog),
        submenu_defaults_json => $json->encode($submenu_defaults),
        menu_to_category_json => $json->encode($menu_to_category),
        available_menus     => $self->admin_menus_for_site($c, $sitename),
    };
}

# Live HTML preview for page editor (renders like /page/ view with theme CSS).
sub preview_body :Path('/admin/pages/preview') :Args(0) {
    my ($self, $c) = @_;

    # Same editor+ check as /pages/create and /pages/edit. Do not use AdminAuth
    # here (admin-only); the rest of the /admin area stays on AdminAuth.
    unless ($self->_check_admin_access($c)) {
        $c->response->status(403);
        $c->response->body('Access denied');
        return;
    }

    my $body     = $c->req->param('body')     // '';
    my $sitename = $c->req->param('sitename')  || $c->session->{SiteName} || 'CSC';
    my $theme_name = 'default';
    eval {
        $theme_name = $c->model('ThemeConfig')->get_site_theme($c, $sitename) || 'default';
    };

    $c->stash(
        preview_body     => $body,
        preview_theme    => $theme_name,
        preview_sitename => $sitename,
        no_wrapper       => 1,
        template         => 'pages/preview_frame.tt',
    );
}

# Sites the current admin may assign pages to (dropdown in /admin/pages).
sub admin_available_sites {
    my ($self, $c) = @_;
    my $current = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';

    if (lc($current) eq 'csc') {
        my @names;
        eval {
            my @sites = $c->model('DBEncy')->resultset('Site')->search(
                {}, { order_by => 'name' }
            )->all;
            @names = map { $_->name } @sites;
        };
        return \@names if @names;
        return ['CSC'];
    }

    my %seen;
    my @names;
    my $user_id = $c->session->{user_id};
    if ($user_id) {
        eval {
            my @rows = $c->model('DBEncy')->resultset('UserSiteRole')->search({
                user_id   => $user_id,
                is_active => 1,
                role      => 'admin',
            })->all;
            for my $sr (@rows) {
                my $site = eval { $sr->site };
                next unless $site && $site->name;
                next if $seen{ $site->name }++;
                push @names, $site->name;
            }
        };
    }
    unless ($seen{$current}) {
        push @names, $current;
    }
    return \@names;
}

# Action to manage/administer pages in the page table
sub pages :Path('/admin/pages') :Args(0) {
    my ($self, $c) = @_;
    
    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'pages')) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'pages',
            "Access denied for pages - username: " . ($c->session->{username} || 'none'));
        $c->flash->{error_msg} = "Access denied. Admin access required.";
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }
    
    my $db_ency = $c->model('DBEncy');
    my $action = $c->req->param('action') || 'list';
    my $error_msg;
    my $success_msg;
    
    my $current_sitename = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    
    # Fetch site display names for mapping
    my %site_display_map;
    eval {
        my @all_sites_db = $db_ency->resultset('Site')->all;
        foreach my $s (@all_sites_db) {
            $site_display_map{$s->name} = $s->site_display_name || $s->name;
        }
    };
    $c->stash(site_display_map => \%site_display_map);
    
    # Get available roles for the current site
    my @site_roles_db = ();
    eval {
        @site_roles_db = $db_ency->resultset('SiteRole')->search(
            { sitename => $current_sitename },
            { order_by => 'role_name' }
        )->all;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'pages', "Error fetching site roles: $@");
    }
    
    my %seen_roles = map { $_ => 1 } qw(public normal member editor developer helpdesk admin WorkshopLeader);
    my @available_roles = qw(public normal member editor developer helpdesk admin WorkshopLeader);
    
    foreach my $r (@site_roles_db) {
        my $name = $r->role_name;
        unless ($seen_roles{$name}) {
            $seen_roles{$name} = 1;
            push @available_roles, $name;
        }
    }
    $c->stash(available_roles => \@available_roles);
    
    # Get all sites for sharing options
    my @all_sites_list = ();
    eval {
        @all_sites_list = $db_ency->resultset('Site')->search({}, { order_by => 'name' })->all;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'pages', "Error fetching sites: $@");
    }
    my @site_names_all = map { $_->name } @all_sites_list;
    my %seen_sites = map { $_ => 1 } @site_names_all;
    foreach my $s (qw(CSC HelpDesk Apiary Weather ENCY Workshops Planning)) {
        unless ($seen_sites{$s}) {
            push @site_names_all, $s;
            $seen_sites{$s} = 1;
        }
    }
    $c->stash(all_sites => \@site_names_all);
    
    my $available_sites_list = $self->admin_available_sites($c);
    $c->stash(
        available_sites => $available_sites_list,
        is_csc          => (lc($current_sitename) eq 'csc'),
    );
    
    if ($action eq 'create') {
        my $extras = $self->admin_page_form_extras($c, $current_sitename);
        $c->stash(
            show_form => 'create',
            page_item => { sitename => $current_sitename, menu => 'Main', submenu => '' },
            %$extras,
        );
    }
    elsif ($action eq 'edit') {
        my $id = $c->req->param('id');
        my $page_item = $db_ency->resultset('Page')->find($id);
        if ($page_item) {
            if ($current_sitename ne 'CSC' && $page_item->sitename ne $current_sitename) {
                $c->flash->{error_msg} = "Access denied. Page belongs to a different site.";
                $c->response->redirect($c->uri_for('/admin/pages'));
                return;
            }
            my $page_role = $page_item->roles || '';
            if ($page_role && !$seen_roles{$page_role}) {
                $seen_roles{$page_role} = 1;
                push @available_roles, $page_role;
            }
            my $extras = $self->admin_page_form_extras($c, $page_item->sitename);
            $c->stash(
                show_form => 'edit',
                page_item => $page_item,
                %$extras,
            );
        } else {
            $c->flash->{error_msg} = "Page not found.";
            $c->response->redirect($c->uri_for('/admin/pages'));
            return;
        }
    }
    elsif ($action eq 'save') {
        $self->ensure_page_submenu_column($c);
        my $id = $c->req->param('id');
        my $sitename = $c->req->param('sitename') || 'CSC';
        my $menu = $c->req->param('menu') || 'main';
        my $submenu = $c->req->param('submenu') || '';
        my $page_code = $c->req->param('page_code') || '';
        my $title = $c->req->param('title') || '';
        my $body = $c->req->param('body') || '';
        my $description = $c->req->param('description');
        my $keywords = $c->req->param('keywords');
        my $link_order = $c->req->param('link_order') || 0;
        my $status = $c->req->param('status') || 'active';
        my $roles = $c->req->param('roles') || 'public';
        my $share_with = $c->req->param('share_with') || '';
        
        # Sitename must be one the admin has access to
        my %allowed_site = map { $_ => 1 } @{ $self->admin_available_sites($c) };
        unless ($allowed_site{$sitename}) {
            $error_msg = "Invalid site '$sitename'. Choose a site you have access to.";
            $sitename  = $current_sitename;
        }
        
        if ($page_code eq '' || $title eq '' || $body eq '') {
            $error_msg = "Page Code, Title, and Body are required fields.";
            my $page_data = {
                id => $id,
                sitename => $sitename,
                menu => $menu,
                submenu => $submenu,
                page_code => $page_code,
                title => $title,
                body => $body,
                description => $description,
                keywords => $keywords,
                link_order => $link_order,
                status => $status,
                roles => $roles,
                share_with => $share_with,
            };
            my $extras = $self->admin_page_form_extras($c, $sitename);
            $c->stash(
                show_form => $id ? 'edit' : 'create',
                page_item => $page_data,
                error_msg => $error_msg,
                %$extras,
            );
        }
        else {
            my $exists_cond = {
                sitename  => $sitename,
                page_code => $page_code,
            };
            if ($id) {
                $exists_cond->{id} = { '!=' => $id };
            }
            my $exists = $db_ency->resultset('Page')->search($exists_cond)->first;
            if ($exists) {
                $error_msg = "Duplicate page code '$page_code' for site '$sitename'. Each site can have one page with this code.";
                my $page_data = {
                    id => $id,
                    sitename => $sitename,
                    menu => $menu,
                    submenu => $submenu,
                    page_code => $page_code,
                    title => $title,
                    body => $body,
                    description => $description,
                    keywords => $keywords,
                    link_order => $link_order,
                    status => $status,
                    roles => $roles,
                    share_with => $share_with,
                };
                my $extras = $self->admin_page_form_extras($c, $sitename);
                $c->stash(
                    show_form => $id ? 'edit' : 'create',
                    page_item => $page_data,
                    error_msg => $error_msg,
                    %$extras,
                );
            }
            else {
                my $confirm_warn = $c->req->param('confirm_sensitive_warnings') ? 1 : 0;
                my $req_page_type = $c->req->param('page_type');
                my $save_res;
                eval {
                    if ($id) {
                        my $page_item = $db_ency->resultset('Page')->find($id);
                        die "Page not found." unless $page_item;
                        if ($current_sitename ne 'CSC' && $page_item->sitename ne $current_sitename) {
                            die "Access denied: cannot edit page belonging to another site.";
                        }
                        my %upd = (
                            sitename    => $sitename,
                            menu        => $menu,
                            page_code   => $page_code,
                            title       => $title,
                            body        => $body,
                            description => $description,
                            keywords    => $keywords,
                            link_order  => $link_order,
                            (defined $req_page_type && $req_page_type ne '' ? (page_type => $self->_normalize_page_type($req_page_type)) : ()),
                            status      => $status,
                            roles       => $roles,
                            share_with  => $share_with,
                        );
                        $upd{submenu} = $submenu if $self->ensure_page_submenu_column($c);
                        $save_res = $self->update_page_record($c, $page_item, \%upd, {
                            confirm_sensitive_warnings => $confirm_warn,
                        });
                    } else {
                        my $current_user = $c->session->{username} || 'admin';
                        my %create = (
                            sitename    => $sitename,
                            menu        => $menu,
                            page_code   => $page_code,
                            title       => $title,
                            body        => $body,
                            description => $description,
                            keywords    => $keywords,
                            link_order  => $link_order,
                            page_type   => $self->_normalize_page_type($req_page_type),
                            status      => $status,
                            roles       => $roles,
                            share_with  => $share_with,
                            created_by  => $current_user,
                        );
                        $create{submenu} = $submenu if $self->ensure_page_submenu_column($c);
                        $save_res = $self->create_page_record($c, \%create, {
                            confirm_sensitive_warnings => $confirm_warn,
                        });
                    }
                };
                if ($@ || !$save_res || !$save_res->{success}) {
                    $error_msg = $@ ? "Database error: $@" : ($save_res->{error} || "Failed to save page.");
                    $c->stash(sensitive_check => $save_res->{sensitive_check}) if $save_res && $save_res->{sensitive_check};
                    my $page_data = {
                        id => $id,
                        sitename => $sitename,
                        menu => $menu,
                        submenu => $submenu,
                        page_code => $page_code,
                        title => $title,
                        body => $body,
                        description => $description,
                        keywords => $keywords,
                        link_order => $link_order,
                        status => $status,
                        roles => $roles,
                        share_with => $share_with,
                    };
                    my $extras = $self->admin_page_form_extras($c, $sitename);
                    $c->stash(
                        show_form => $id ? 'edit' : 'create',
                        page_item => $page_data,
                        error_msg => $error_msg,
                        %$extras,
                    );
                } else {
                    my $msg = $id ? "Page updated successfully." : "Page created successfully.";
                    if ($save_res->{sensitive_check} && $save_res->{sensitive_check}{ai_notice}) {
                        $msg .= ' (' . $save_res->{sensitive_check}{ai_notice} . ')';
                    }
                    $c->flash->{success_msg} = $msg;
                    $c->response->redirect($c->uri_for('/admin/pages'));
                    return;
                }
            }
        }
    }
    elsif ($action eq 'delete') {
        my $id = $c->req->param('id');
        my $page_item = $db_ency->resultset('Page')->find($id);
        if ($page_item) {
            if ($current_sitename ne 'CSC' && $page_item->sitename ne $current_sitename) {
                $c->flash->{error_msg} = "Access denied. Page belongs to a different site.";
            } else {
                eval {
                    $page_item->delete;
                    $c->flash->{success_msg} = "Page deleted successfully.";
                };
                if ($@) {
                    $c->flash->{error_msg} = "Failed to delete page: $@";
                }
            }
        } else {
            $c->flash->{error_msg} = "Page not found.";
        }
        $c->response->redirect($c->uri_for('/admin/pages'));
        return;
    }
    
    if ($action eq 'list') {
        my $search = $c->req->param('search') || '';
        my $filter_site = $c->req->param('filter_site') || '';
        my $filter_status = $c->req->param('filter_status') || '';
        
        my %search_cond;
        if ($current_sitename ne 'CSC') {
            # Show pages belonging to this site OR pages shared with this site
            $search_cond{'-or'} = [
                { sitename => $current_sitename },
                { share_with => 'all' },
                { share_with => { 'like' => "%$current_sitename%" } }
            ];
            if ($search) {
                $search_cond{'-and'} = [
                    { '-or' => delete $search_cond{'-or'} },
                    { '-or' => [
                        { title     => { like => "%$search%" } },
                        { page_code => { like => "%$search%" } }
                    ]}
                ];
            }
        } else {
            # CSC admin - can filter by site
            if ($filter_site) {
                $search_cond{sitename} = $filter_site;
            }
            if ($search) {
                $search_cond{'-or'} = [
                    { title     => { like => "%$search%" } },
                    { page_code => { like => "%$search%" } },
                ];
            }
        }
        if ($filter_status) {
            $search_cond{status} = $filter_status;
        }
        
        my @pages = $db_ency->resultset('Page')->search(\%search_cond, {
            order_by => ['sitename', 'menu', 'link_order']
        })->all;
        
        my @site_names;
        if ($current_sitename ne 'CSC') {
            push @site_names, $current_sitename;
        } else {
            my @sites = $db_ency->resultset('Page')->search({}, {
                select => ['sitename'],
                distinct => 1,
            })->all;
            @site_names = map { $_->sitename } @sites;
        }
        
        $c->stash(
            pages            => \@pages,
            site_names       => \@site_names,
            site_display_map => $c->stash->{site_display_map},
            search           => $search,
            filter_site      => $current_sitename ne 'CSC' ? $current_sitename : $filter_site,
            filter_status    => $filter_status,
        );
    }
    
    $c->stash(
        template => 'admin/pages.tt',
        success_msg => $c->flash->{success_msg} || $c->stash->{success_msg},
        error_msg => $c->flash->{error_msg} || $c->stash->{error_msg},
        current_site  => $current_sitename,
        page_title => 'Page Management',
        ScriptDisplayName => 'Admin',
    );
}

__PACKAGE__->meta->make_immutable;

1;
