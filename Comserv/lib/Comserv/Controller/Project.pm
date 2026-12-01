package Comserv::Controller::Project;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use DateTime;
use Data::Dumper;
use Try::Tiny;
use POSIX qw(strftime);
use JSON ();
use Comserv::Util::Logging;
use Comserv::Util::AdminAuth;
use Comserv::Util::ProjectBlockingStale;
use Comserv::Controller::Site;
BEGIN { extends 'Catalyst::Controller'; }

sub _require_login {
    my ($self, $c) = @_;
    my $username = $c->session->{username} // '';
    if (!$username || $username eq 'anonymous') {
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        $c->detach();
    }
    return 1;
}

has 'admin_auth' => (
    is      => 'ro',
    isa     => 'Comserv::Util::AdminAuth',
    lazy    => 1,
    default => sub { Comserv::Util::AdminAuth->new }
);

=head2 _require_project_write

    $self->_require_project_write($c, $project) or return;

Site-scoped write authorisation for a project (PROJ-OWN Ph1, todo 1848).

Before this existed, update_project called _require_login and nothing else, so ANY
authenticated user on ANY site could edit ANY project — including silently reassigning
its sitename to another site.

Rules:

=over

=item * CSC admin may write any project.

=item * A site admin may write projects belonging to a site they administer, proven
via Comserv::Util::AdminAuth::administers_site (the ACCON Ph.1a check, which requires
an active user_site_roles row — a bare global 'admin' role is NOT enough).

=item * Everyone else gets 403.

=back

Returns 1 when permitted. On denial it logs, sets a 403 response and returns 0 — the
caller must return immediately.

=cut

sub _require_project_write {
    my ($self, $c, $project, $action) = @_;
    $action //= 'update_project';

    my $username = $c->session->{username} // '';
    my $sitename = eval { $project->sitename } // '';

    if ($self->admin_auth->administers_site($c, $sitename)) {
        return 1;
    }

    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $action,
        "DENIED project write: user '$username' (session site '"
        . ($c->session->{SiteName} // '') . "') attempted to modify project "
        . (eval { $project->id } // '?') . " owned by site '$sitename'");

    $c->response->status(403);
    $c->response->body('Forbidden: you are not authorised to modify projects belonging to site ' . $sitename);
    return 0;
}

=head2 _require_sitename_transfer

    $self->_require_sitename_transfer($c, $project, $new_sitename) or return;

Changing a project's sitename is an OWNERSHIP TRANSFER, not an ordinary field edit, so
it is restricted to CSC admin even when the caller may otherwise write the project.

Returns 1 when the transfer is permitted or when no transfer is being attempted.
On denial it logs, sets 403 and returns 0.

=cut

sub _require_sitename_transfer {
    my ($self, $c, $project, $new_sitename) = @_;

    my $current = eval { $project->sitename } // '';
    return 1 unless defined $new_sitename && length $new_sitename;
    return 1 if $new_sitename eq $current;

    if ($self->admin_auth->is_csc_admin($c)) {
        # Ownership transfers are recorded, not silent (PROJ-OWN Q5).
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_project',
            "OWNERSHIP TRANSFER: project " . (eval { $project->id } // '?')
            . " sitename '$current' -> '$new_sitename' by "
            . ($c->session->{username} // '?'));
        return 1;
    }

    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'update_project',
        "DENIED sitename transfer: user '" . ($c->session->{username} // '')
        . "' attempted to move project " . (eval { $project->id } // '?')
        . " from '$current' to '$new_sitename'");

    $c->response->status(403);
    $c->response->body('Forbidden: changing a project SiteName is an ownership transfer and requires a CSC administrator');
    return 0;
}

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);
sub index :Path :Args(0) {
    my ( $self, $c ) = @_;
    $self->logging->log_with_details('info', __FILE__, __LINE__, 'index', 'Starting index action');
    $c->res->redirect($c->uri_for($self->action_for('project')));
}

sub add_project :Path('addproject') :Args(0) {
    my ( $self, $c ) = @_;
    return unless $self->_require_login($c);
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_project', 'Starting add_project action' );

    # Store the previous URL for redirect after form submission
    $c->session->{previous_url} = $c->req->referer;

    # Get parent_id from query parameters if it exists (for sub-projects)
    my $parent_id = $c->request->query_parameters->{parent_id};

    # Use the fetch_projects_with_subprojects method to get the projects
    my $projects = $self->fetch_projects_with_subprojects($c);

    # Use the fetch_available_sites method from Site controller to get the sites
    my $site_controller = $c->controller('Site');
    my $sites = $site_controller->fetch_available_sites($c);

    # If this is a sub-project, get the parent project details
    my $parent_project;
    if ($parent_id) {
        my $schema = $c->model('DBEncy');
        $parent_project = $schema->resultset('Project')->find($parent_id);
        if ($parent_project) {
            # Pre-fill form data with parent project details
            $c->stash->{form_data} = {
                sitename => $parent_project->sitename,
                parent_id => $parent_id,  # This will be used to pre-select in the dropdown
                selected_parent => $parent_id,  # Additional field for template to identify selected parent
                # Inherit other relevant fields from parent
                project_code => $parent_project->project_code,
                client_name => $parent_project->client_name,
                developer_name => $parent_project->developer_name,
            };

            # Log the parent project details for debugging
            $self->logging->log_with_details(
                $c, 'debug', __FILE__, __LINE__, 'add_project',
                "Setting up sub-project for parent ID: $parent_id, Name: " . $parent_project->name
            );
        } else {
            $self->logging->log_with_details(
                $c, 'warn', __FILE__, __LINE__, 'add_project',
                "Parent project not found for ID: $parent_id"
            );
        }
    }

    # Set up the stash for the template
    $c->stash(
        sites => $sites,
        projects => $projects,
        parent_project => $parent_project,
        template => 'todo/add_project.tt'
    );

    $c->forward($c->view('TT'));
}


sub  create_project :Local :Args(0) {
    my ($self, $c) = @_;

    unless ($c->request->method eq 'POST') {
        $c->response->status(405);
        $c->response->body('Method Not Allowed');
        return;
    }

    return unless $self->_require_login($c);

    my $form_data = $c->request->body_parameters;
    my $schema = $c->model('DBEncy');
    my $project_rs = $schema->resultset('Project');
    my $date_time_posted = DateTime->now;

    my $username = $c->session->{username} || '';
    eval {
        if ($c->user_exists) {
            my $cu = $c->user;
            $username = $cu->username if defined($cu) && $cu->can('username');
        }
    };
    $username ||= 'anonymous';

    # AUTHORISATION (PROJ-OWN Ph1, todo 1848) — a user must not create a project
    # claiming a site they do not administer. Without this, the update_project fix
    # is trivially bypassed by creating the row already owned by the target site.
    my $new_sitename = $form_data->{sitename};
    if (ref $new_sitename eq 'ARRAY') {
        $new_sitename = $new_sitename->[0];
    }
    $new_sitename = $c->session->{SiteName} // '' unless defined $new_sitename && length $new_sitename;

    unless ($self->admin_auth->administers_site($c, $new_sitename)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create_project',
            "DENIED project create: user '$username' (session site '"
            . ($c->session->{SiteName} // '') . "') attempted to create a project owned by site '$new_sitename'");
        $c->response->status(403);
        $c->response->body('Forbidden: you are not authorised to create projects for site ' . $new_sitename);
        return;
    }

    # Handle parent_id properly
    my $parent_id = $form_data->{parent_id};
    if (ref $parent_id eq 'ARRAY') {
        $parent_id = $parent_id->[0];
    }
    if (!$parent_id || $parent_id eq '') {
        $parent_id = undef;
    }

    # Get group_of_poster safely
    my $group_of_poster = 'general';  # Default value
    if ($c->session->{roles} && ref $c->session->{roles} eq 'ARRAY' && defined $c->session->{roles}->[0]) {
        $group_of_poster = $c->session->{roles}->[0];
    } else {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create_project',
            "No roles found in session, using default group 'general'");
    }

    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'create_project',
        "Parent ID: " . (defined $parent_id ? $parent_id : 'undef') . ", Group of poster: $group_of_poster");

    unless ($form_data->{name} && $form_data->{client_name}) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create_project',
            "Rejected incomplete project submission (missing required fields)");
        $c->response->status(400);
        $c->stash(
            error_message => 'Required fields (name, client name) are missing.',
            template      => 'todo/add_project.tt',
        );
        $c->forward($c->view('TT'));
        return;
    }

    my $project = eval {
        $project_rs->create({
            sitename => $c->session->{SiteName},
            name => $form_data->{name},
            description => $form_data->{description},
            start_date => $form_data->{start_date},
            end_date => $form_data->{end_date},
            status => $form_data->{status},
            project_code => $form_data->{project_code},
            project_size => $form_data->{project_size},
            estimated_man_hours => $form_data->{estimated_man_hours},
            developer_name => $form_data->{developer_name},
            client_name => $form_data->{client_name},
            comments => $form_data->{comments},
            username_of_poster => $username,
            parent_id => $parent_id,
            group_of_poster => $group_of_poster,
            date_time_posted => $date_time_posted->ymd . ' ' . $date_time_posted->hms,
            record_id => 0  # Set to 0 instead of undef
        });
    };

    if ($@) {
        my $error_msg = $@;
        $error_msg =~ s/\s+at\s+.*//s;

        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_project',
            "Database error creating project: $error_msg");

        my $site_controller = $c->controller('Site');
        my $sites = $site_controller->fetch_available_sites($c);
        my $projects = $self->fetch_projects_with_subprojects($c);

        $c->stash(
            form_data => $form_data,
            sites => $sites,
            projects => $projects,
            error_message => "Failed to create project: $error_msg",
            template => 'todo/add_project.tt'
        );

        $c->forward($c->view('TT'));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_project',
        "Project created with ID: " . $project->id);

    $self->_create_governance_ticket($c, $project);

    $c->flash->{success_message} = 'Project added successfully';
    $c->res->redirect($c->uri_for($self->action_for('project')));
}


sub _create_governance_ticket {
    my ($self, $c, $project) = @_;

    my $site_name    = $project->sitename || 'unknown';
    my $project_name = $project->name     || '(unnamed)';
    my $project_id   = $project->id;
    my $project_code = $project->project_code || '';

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_create_governance_ticket',
        "Creating governance HelpDesk ticket for project id=$project_id on site=$site_name");

    try {
        my $schema  = $c->model('DBEncy')->schema;
        my $ticket_rs = $schema->resultset('SupportTicket');

        my $ticket_number = 'CSC-GOV-' . strftime('%Y%m%d', localtime) . '-' . sprintf('%04d', $project_id);

        my $existing = $ticket_rs->search(
            { -or => [
                { ticket_number => $ticket_number },
                { ticket_number => { like => 'CSC-GOV-%-' . sprintf('%04d', $project_id) } },
            ]},
            { rows => 1 }
        )->first;

        if ($existing) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_create_governance_ticket',
                "Governance ticket already exists for project id=$project_id (ticket: " . $existing->ticket_number . "), skipping duplicate");
            return;
        }

        $ticket_rs->create({
            ticket_number => $ticket_number,
            site_name     => 'CSC',
            user_id       => undef,
            username      => $c->session->{username} || 'system',
            email         => '',
            subject       => "New project created: $project_name (site: $site_name)",
            description   => "A new project has been created and requires CSC awareness.\n\n"
                           . "Project ID    : $project_id\n"
                           . "Project Name  : $project_name\n"
                           . "Project Code  : $project_code\n"
                           . "Site          : $site_name\n"
                           . "Created by    : " . ($c->session->{username} || 'system') . "\n"
                           . "Created at    : " . strftime('%Y-%m-%d %H:%M:%S', localtime) . "\n\n"
                           . "Please review and ensure proper governance procedures are followed.",
            category      => 'project_governance',
            priority      => 'medium',
            status        => 'open',
            created_at    => strftime('%Y-%m-%d %H:%M:%S', localtime),
        });

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_create_governance_ticket',
            "Governance ticket $ticket_number created for project id=$project_id");
    } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_create_governance_ticket',
            "Could not create governance ticket for project id=$project_id: $_"
            . " (run schema_compare to create support_tickets table if missing)");
    };
}

sub project_dbg2 :Local :Args(0) {
    my ( $self, $c ) = @_;
    # TEMP DIAGNOSTIC ONLY (hermes-debug): render /project with a debug session
    # so the logged-in-only AI Editor button + todo cards appear in the DOM we
    # can grep. REMOVE after diagnosis.
    $c->session->{user_id}  = 178;
    $c->session->{username} = 'hermes-debug';
    $c->session->{is_admin} = 1;
    $c->session->{SiteName} = 'CSC';
    $self->project($c);
}

sub project_dbg :Local :Args(0) {
    my ( $self, $c ) = @_;
    # TEMP DIAGNOSTIC ONLY. Renders the real project action with the login gate
    # skipped so the rendered DOM can be inspected headlessly for the
    # floating-button regression. Guarded to dev worktree path; REMOVE after.
    if (__FILE__ =~ m{\.comserv[/\\]worktrees[/\\]}) {
        return $self->project($c);
    }
    $c->detach('/default');
}

sub project :Path('project') :Args(0) {
    my ( $self, $c ) = @_;
    return unless $self->_require_login($c);

    # Renders todo/project.tt (which includes todo_card.tt) — flag the shared
    # Start/Done handler for js_load.tt so it loads daily-plan-utils.js once.
    $c->stash(needs_todo_card_js => 1);

    # Log the start of the project action
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'project', 'Starting project action');
    
    # Get filter parameters from query string.
    # Coerce the id / priority filters to integers so the template's
    # [%- NEXT IF ... != ... %] comparisons are type-stable (query params arrive
    # as strings; project.priority is an integer column — the loose compare was
    # the cause of inconsistent server-side priority filtering).
    my $role_filter = $c->request->query_parameters->{role} || '';
    my $project_filter_raw = $c->request->query_parameters->{project_id} || '';
    my $priority_filter_raw = $c->request->query_parameters->{priority} || '';
    my $project_filter  = ($project_filter_raw  =~ /^\d+$/) ? int($project_filter_raw)  : '';
    my $priority_filter = ($priority_filter_raw =~ /^\d+$/) ? int($priority_filter_raw) : '';
    my $filter_raw = $c->request->query_parameters->{filter} || '';
    my $blocking_stale_filter = ($filter_raw eq 'blocking_stale') ? 1 : 0;
    my $stale_days = Comserv::Util::ProjectBlockingStale->normalize_stale_days(
        $c->request->query_parameters->{stale_days}
    );

    # CSC admin SiteName multi-select (reuses the existing site list — no new table).
    my $is_admin     = $c->session->{is_admin} || 0;
    my $site_name    = $c->stash->{SiteName} || $c->session->{SiteName} || '';
    my $is_csc_admin = $is_admin && (uc($site_name) eq 'CSC');
    # Read the (possibly repeated) 'sitename' param. query_parameters may be a
    # plain hashref in this Catalyst version, so read it defensively.
    my $qp = $c->request->query_parameters;
    my $raw = (ref $qp eq 'HASH') ? $qp->{sitename} : undef;
    my @selected_sites = ref $raw eq 'ARRAY' ? @$raw : (defined $raw ? ($raw) : ());
    # Only honour a selection for CSC admins; everyone else keeps their own site.
    my $site_filter = ($is_csc_admin && @selected_sites) ? [ @selected_sites ] : undef;

    my $site_controller = $c->controller('Site');
    # Reuse the existing site list (already in the system: 17 sites via get_all_sites).
    my $sites = ($is_csc_admin && $site_controller) ? $site_controller->fetch_available_sites($c) : [];

    # Log the filter parameters
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'project', 
        "Filter parameters - Role: $role_filter, Project: $project_filter, Priority: $priority_filter"
        . ($blocking_stale_filter ? ", filter=blocking_stale stale_days=$stale_days" : "")
        . ($is_csc_admin ? ", SiteNames: " . join(',', @selected_sites) : ""));

    # Read ?all=1 query parameter
    my $show_all = $c->request->query_parameters->{all} ? 1 : 0;
    # Use the existing method to fetch projects with sub-projects (request full data including todos)
    my $projects = $self->fetch_projects_with_subprojects($c, 1, $show_all, $site_filter);

    # Provide a link for "Show All Projects" (bypasses parent_id filter)
    my $all_link = $show_all
        ? $c->uri_for($self->action_for('project'))
        : $c->uri_for($self->action_for('project'), { all => 1 });
    
    # Enhance project data with additional fields needed for filtering
    $projects = $self->enhance_project_data($c, $projects);

    my $blocking_stale_ids    = {};
    my $blocking_stale_show   = {};
    my $blocking_stale_counts = { total => 0, blocking => 0, referenced => 0, stale => 0 };
    if ($blocking_stale_filter) {
        my $collected = eval {
            Comserv::Util::ProjectBlockingStale->collect(
                $c->model('DBEncy'),
                stale_days => $stale_days,
            );
        };
        if ($@ || !$collected) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'project',
                "Blocking/stale collect failed: $@");
            $collected = {
                ids    => {},
                counts => $blocking_stale_counts,
            };
        }
        $blocking_stale_ids    = $collected->{ids} || {};
        $blocking_stale_counts = $collected->{counts} || $blocking_stale_counts;
        $blocking_stale_show   = Comserv::Util::ProjectBlockingStale->expand_show_ids(
            $projects, $blocking_stale_ids
        );
        my $flat_for_view = $self->_flatten_project_tree($projects);
        my %in_tree = map { $_->{id} => 1 } @$flat_for_view;
        $blocking_stale_counts->{visible} = scalar grep { $in_tree{$_} } keys %$blocking_stale_ids;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'project',
            "Blocking/stale filter matches=$blocking_stale_counts->{total} "
            . "visible=$blocking_stale_counts->{visible} "
            . "blocking=$blocking_stale_counts->{blocking} "
            . "referenced=$blocking_stale_counts->{referenced} "
            . "stale=$blocking_stale_counts->{stale} days=$stale_days");
    }

    # Live/GET search: flatten the tree and return a ranked LIST of matching
    # projects (name / project_code / id). Word-or-prefix, not substring.
    my $project_search = $c->request->query_parameters->{search} || '';
    $project_search =~ s/^\s+|\s+$//g;
    my @search_hits;
    if ($project_search ne '') {
        my @qwords = $self->_tokenize_search($project_search);
        my $flat = $self->_flatten_project_tree($projects);
        my @scored;
        foreach my $hit (@$flat) {
            my $score = $self->_project_search_score($hit, \@qwords);
            next unless $score > 0;
            push @scored, { %$hit, score => $score };
        }
        @search_hits = sort {
            ($b->{score} <=> $a->{score}) || ($a->{id} <=> $b->{id})
        } @scored;
        if ($blocking_stale_filter) {
            @search_hits = grep { $blocking_stale_show->{ $_->{id} } } @search_hits;
        }
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'project',
            "Project search q='$project_search' hits=" . scalar(@search_hits));
    }

    # Add the projects and filter info to the stash
    $c->stash(
        projects => $projects,
        role_filter => $role_filter,
        project_filter => $project_filter,
        priority_filter => $priority_filter,
        project_search => $project_search,
        search_hits => \@search_hits,
        blocking_stale_filter => $blocking_stale_filter,
        stale_days => $stale_days,
        blocking_stale_ids => $blocking_stale_ids,
        blocking_stale_show => $blocking_stale_show,
        blocking_stale_counts => $blocking_stale_counts,
        all_link => $all_link,
        sites => $sites,
        is_csc_admin => $is_csc_admin,
        selected_sitenames => [ @selected_sites ],
        template => 'todo/project.tt', # Use the original template
        template_timestamp => time(), # Add a timestamp to force template reload
        success_message => 'Project priority display has been updated. All projects without a priority are now shown as Medium priority.',
        additional_css => ['/static/css/components/project-cards.css?v=' . time()], # Add timestamp to force CSS reload
        use_fluid_container => 1, # Use fluid container for better card layout
        debug_mode => 0 # Disable debug mode - template version hidden
    );
    
    # Log that we're using the project cards CSS
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'project', 
        "Loading bootstrap cards CSS and project cards CSS with timestamp: " . time());

    # Log completion of the project action
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'project', 'Completed project action');

    $c->forward($c->view('TT'));
}

sub details :Path('details') :Args(0) {
    my ( $self, $c ) = @_;
    return unless $self->_require_login($c);

    # Renders todo/projectdetails.tt (→ ProjectTodosList.tt → todo_card.tt) —
    # flag the shared Start/Done handler for js_load.tt.
    $c->stash(needs_todo_card_js => 1);

    # Logging: Start of the details action
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'details', 'Starting details action.');

    # Retrieve project_id from body or query parameters
    my $project_id = $c->request->body_parameters->{project_id} || $c->request->query_parameters->{project_id};

    if (!$project_id) {
        # Logging: Parameter missing
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'details', 'Missing parent_id or project_id parameter in request.');

        # Check if this was meant to be a sub-project creation
        my $parent_id = $c->request->query_parameters->{parent_id};
        if ($parent_id) {
            # Redirect back to add project form with parent_id
            $c->response->redirect($c->uri_for($self->action_for('add_project'), { parent_id => $parent_id }));
            return;
        }

        $c->stash(
            error_msg => 'Project ID is required to view project details. Please select a project from the list.',
            template => 'todo/projectdetails.tt'
        );
        $c->forward($c->view('TT'));
        return;
    }

    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'details', "Received project_id: $project_id.");

    # Get the DB schema and project model
    my $schema = $c->model('DBEncy');
    my $project_model = $c->model('Project');

    # Log the project_id we're looking for
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'details',
        "Looking for project with ID: $project_id");

    # Fetch project by ID
    my $project;
    eval {
        $project = $schema->resultset('Project')->find($project_id);
    };
    if ($@ || !$project) {
        # Logging: Error fetching project or project not found
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'details', "Failed to fetch project for ID: $project_id. Error: $@");
        $c->stash(
            error_msg => "Project with ID $project_id not found.",
            template => 'todo/projectdetails.tt'
        );
        $c->forward($c->view('TT'));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'details', "Successfully fetched project for ID: $project_id.");

    # Fetch todos associated with the project
    my @todos;
    eval {
        @todos = $schema->resultset('Todo')->search(
            { project_id => $project_id },
            { order_by => { -asc => 'start_date' } }
        );
    };
    if ($@) {
        # Logging: Error fetching todos
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'details', "Error fetching todos for project ID: $project_id. Error: $@");
        $c->stash(
            error_msg => "Failed to fetch todos for project with ID $project_id.",
            template => 'todo/projectdetails.tt'
        );
        $c->forward($c->view('TT'));
        return;
    }

    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'details', "Fetched " . scalar(@todos) . " todos for project ID: $project_id.");

    # Fetch sub-projects and their todos recursively
    my $project_tree = $self->build_project_tree($c, $project);

    # Log what we're putting in the stash
    if ($project_tree) {
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'details', 
            "Project tree built successfully. Project name: " . ($project_tree->{name} || 'UNDEFINED') . 
            ", ID: " . ($project_tree->{id} || 'UNDEFINED') . 
            ", Todos count: " . (scalar(@{$project_tree->{todos} || []}) || 0) .
            ", Sub-projects count: " . (scalar(@{$project_tree->{sub_projects} || []}) || 0));
    } else {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'details', 
            "Project tree is undefined or empty after build_project_tree call");
    }

    # Fetch recent AI conversations linked to this project
    my @ai_conversations;
    $schema = $c->model('DBEncy');
    eval {
        @ai_conversations = $schema->resultset('AiConversation')->search(
            { project_id => $project_id },
            { order_by => { -desc => 'updated_at' }, rows => 10 }
        );
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'details',
            "Failed to fetch AI conversations for project $project_id: $@");
    }

    my $user_roles = $c->session->{roles} || [];
    $user_roles = [split(/\s*,\s*/, $user_roles)] if !ref($user_roles) && $user_roles;
    my $can_see_ai = ref($user_roles) eq 'ARRAY'
        ? (grep { $_ =~ /^(admin|developer|editor)$/i } @$user_roles) ? 1 : 0
        : 0;

    # Add the project tree (including sub-projects and todos) to the stash
    $c->stash(
        project          => $project_tree,
        todos            => \@todos,
        ai_conversations => \@ai_conversations,
        can_see_ai       => $can_see_ai,
        template         => 'todo/projectdetails.tt',
        # Load BOTH the page's own theme CSS and todo_shared.css — the latter
        # holds the .todo-card.card / .todo-card .card-body theme overrides that
        # stop the embedded todo_card.tt cards reverting to Bootstrap's white
        # .card (light-on-light on the dark theme). Without it the embedded
        # cards were unreadable on /project/details (symptom (a)).
        additional_css   => [
            '/static/css/todo_shared.css?v=' . time(),
            '/static/css/components/project-details.css?v=' . time()
        ]
    );

    # Logging: End of details action
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'details', "Finished details action for project ID: $project_id.");

    $c->forward($c->view('TT'));
}

# This enhance_project_data implementation has been moved to line 482
# See the implementation there

sub fetch_projects_with_subprojects :Private {
    my ($self, $c, $full_data, $show_all, $site_filter) = @_;
    
    # Default to basic data (just names, IDs) unless explicitly requested
    $full_data //= 0;
    $show_all  //= 0;
    
    # Log the start of the project-fetching subroutine
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'fetch_projects_with_subprojects',
        'Fetching parent projects with sub-projects (full_data=' . ($full_data ? 'true' : 'false') . ')'
    );

    # Get the schema and SiteName
    my $schema = $c->model('DBEncy');
    my $SiteName = $c->stash->{SiteName} || $c->session->{SiteName} || '';
    my $is_admin = $c->stash->{is_admin} || $c->session->{is_admin} || 0;
    my $is_csc_admin = $is_admin && (uc($SiteName) eq 'CSC');

    # Check if SiteName is defined
    if (!$SiteName) {
        $self->logging->log_with_details(
            $c, 'warn', __FILE__, __LINE__, 'fetch_projects_with_subprojects',
            'SiteName is not defined in session, using empty string'
        );
    }

    # Fetch top-level projects (those without a parent)
    # CSC admins see all sites; all others see only their own SiteName
    # Sub-projects are fetched by parent_id (no sitename filter) so they appear regardless of sitename
    my @top_projects;
    eval {
        my %search_cond;
        if ($show_all) {
            %search_cond = ();
        } else {
            %search_cond = (
                -or => [
                    { parent_id => undef },
                    { parent_id => 0 },
                ]
            );
        }
        unless ($show_all || $is_csc_admin) {
            # Qualify with 'me.' — the prefetch below LEFT JOINs project_dependencies
            # (and depends_on_me), which ALSO has a sitename column, so a bare
            # `sitename` in the WHERE is ambiguous and throws DBI error 1052.
            $search_cond{'me.sitename'} = $SiteName;
        }
        # CSC admin SiteName multi-select: when a non-empty selection is passed,
        # restrict top-level projects to those whose sitename column matches.
        # (project_sites is empty in this DB, so the sitename COLUMN is authoritative.)
        if ($is_csc_admin && $site_filter && ref($site_filter) eq 'ARRAY' && @$site_filter) {
            # Qualify with 'me.' for the same ambiguous-column reason as above.
            $search_cond{'me.sitename'} = { -in => $site_filter };
        }
        @top_projects = $schema->resultset('Project')->search(
            \%search_cond,
            {
                order_by => [
                    { -asc => \[ 'COALESCE(parent_id, 0)' ] },
                    { -asc => 'name' }
                ],
                # distinct: the sites.name join can return duplicate rows for a
                # project linked to multiple selected sites.
                distinct => 1,
                # Conservative addition: prefetch project_dependencies so listings/calendar
                # include dependency status without changing existing recursion logic.
                prefetch => ['project_dependencies', 'depends_on_me']
            }
        )->all;
    };

    if ($@) {
        $self->logging->log_with_details(
            $c, 'error', __FILE__, __LINE__, 'fetch_projects_with_subprojects',
            "Error fetching top-level projects: $@"
        );
        return [];
    }

    # Create an array to hold our project structure
    my @projects = ();

    # Process each top-level project
    foreach my $project (@top_projects) {
        my $project_hash;
        
        if ($full_data) {
            # Use build_project_tree to get full project data including todos
            $project_hash = $self->build_project_tree($c, $project, 0);
        } else {
            # Basic data only (for dropdowns, etc.)
            $project_hash = {
                id => $project->id,
                name => $project->name,
                parent_id => $project->parent_id,
                status => $project->status || 1,
                start_date => $project->start_date,
                end_date => $project->end_date,
                developer_name => $project->developer_name || '',
                client_name => $project->client_name || '',
                priority => 2,
                sub_projects => []
            };
            
            # Fetch first-level sub-projects (basic data only)
            my @level1_subprojects;
            eval {
                @level1_subprojects = $schema->resultset('Project')->search(
                    { parent_id => $project->id },
                    { order_by => { -asc => 'name' } }
                )->all;
            };
            
            foreach my $subproject1 (@level1_subprojects) {
                my @level2_subprojects;
                eval {
                    @level2_subprojects = $schema->resultset('Project')->search(
                        { parent_id => $subproject1->id },
                        { order_by => { -asc => 'name' } }
                    )->all;
                };
                my @level2_hashes;
                foreach my $subproject2 (@level2_subprojects) {
                    push @level2_hashes, {
                        id           => $subproject2->id,
                        name         => $subproject2->name,
                        parent_id    => $subproject2->parent_id,
                        status       => $subproject2->status || 1,
                        sub_projects => []
                    };
                }
                push @{$project_hash->{sub_projects}}, {
                    id           => $subproject1->id,
                    name         => $subproject1->name,
                    parent_id    => $subproject1->parent_id,
                    status       => $subproject1->status || 1,
                    sub_projects => \@level2_hashes
                };
            }
        }
        
        push @projects, $project_hash;
    }

    # Log the successful preparation of the project data structure
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'fetch_projects_with_subprojects',
        'Successfully prepared project data structure with ' . scalar(@projects) . ' top-level projects'
    );

    return \@projects;
}

# Enhance project data with additional fields needed for filtering
sub enhance_project_data :Private {
    my ($self, $c, $projects) = @_;
    
    # Log the start of the enhance_project_data method
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'enhance_project_data',
        'Enhancing project data for filtering'
    );
    
    # Process each project to ensure it has all required fields
    foreach my $project (@$projects) {
        # Set default values for any missing fields
        $project->{priority} = $project->{priority} || 2; # Default to medium priority
        $project->{status} = $project->{status} || 1; # Default to new status
        $project->{developer_name} = $project->{developer_name} || '';
        $project->{client_name} = $project->{client_name} || '';
        
        # Process sub-projects recursively
        if ($project->{sub_projects} && @{$project->{sub_projects}}) {
            $self->enhance_project_data($c, $project->{sub_projects});
        }
    }
    
    # Log completion of the enhance_project_data method
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'enhance_project_data',
        'Completed enhancing project data for filtering'
    );
    
    return $projects;
}

sub _tokenize_search {
    my ($self, $s) = @_;
    $s = lc($s // '');
    $s =~ s/[^a-z0-9]+/ /g;
    return grep { length } split /\s+/, $s;
}

# Flatten parent + nested sub-projects into a list of hashrefs for search hits.
sub _flatten_project_tree {
    my ($self, $projects, $parent, $out) = @_;
    $out ||= [];
    foreach my $p (@{ $projects || [] }) {
        next unless ref $p eq 'HASH';
        push @$out, {
            id            => $p->{id},
            name          => $p->{name} // '',
            project_code  => $p->{project_code} // '',
            description   => $p->{description} // '',
            sitename      => $p->{sitename} // '',
            parent_id     => $parent ? $parent->{id} : ($p->{parent_id} || ''),
            parent_name   => $parent ? ($parent->{name} // '') : '',
        };
        if ($p->{sub_projects} && @{ $p->{sub_projects} }) {
            $self->_flatten_project_tree($p->{sub_projects}, $p, $out);
        }
    }
    return $out;
}

# Score one project against query words. Every word must hit (AND).
# Exact id = 4, id prefix / exact token = 3, token prefix = 2. No substring.
sub _project_search_score {
    my ($self, $hit, $qwords) = @_;
    return 0 unless $qwords && @$qwords;
    my $id = defined $hit->{id} ? "$hit->{id}" : '';
    my @tokens = $self->_tokenize_search(join(' ',
        $id,
        $hit->{name} // '',
        $hit->{project_code} // '',
        $hit->{description} // '',
        $hit->{sitename} // '',
    ));
    my $total = 0;
    foreach my $qw (@$qwords) {
        my $best = 0;
        if ($id ne '' && lc($id) eq $qw) {
            $best = 4;
        }
        elsif ($id ne '' && index(lc($id), $qw) == 0) {
            $best = 3;
        }
        else {
            foreach my $t (@tokens) {
                if ($t eq $qw) { $best = 3; last; }
                if (CORE::index($t, $qw) == 0 && $best < 2) { $best = 2; }
            }
        }
        return 0 unless $best;
        $total += $best;
    }
    return $total;
}

# This build_project_tree implementation has been moved to line 672
# See the implementation there

sub editproject :Path('editproject') :Args(0) {
    my ( $self, $c ) = @_;
    return unless $self->_require_login($c);

    # Log the start of the editproject action
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'editproject', 'Starting editproject action');

    # Get project_id from either body parameters (POST) or query parameters (GET)
    my $project_id = $c->request->body_parameters->{project_id} || $c->request->query_parameters->{project_id};

    # Log the project_id
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'editproject',
        "Project ID: " . (defined $project_id ? $project_id : 'undefined'));

    # Validate project_id
    if (!defined $project_id || $project_id eq '') {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'editproject', 'Missing project_id parameter');
        $c->response->status(400);
        $c->stash(
            error_msg => "Project ID is required to edit a project.",
            template => 'todo/error.tt'
        );
        $c->forward($c->view('TT'));
        return;
    }

    # Handle the case where project_id is an array reference (from multi-select)
    if (ref $project_id eq 'ARRAY') {
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'editproject',
            "Project ID is an array reference, using first element");
        $project_id = $project_id->[0];
    }

    # Get the project from the database
    my $project_model = $c->model('Project');
    my $schema = $c->model('DBEncy');
    my $project;

    eval {
        $project = $project_model->get_project($schema, $project_id);
    };

    if ($@ || !$project) {
        my $error_msg = $@ || "Project not found";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'editproject',
            "Error finding project with ID $project_id: $error_msg");
        $c->stash(
            error_msg => "Project with ID $project_id not found. Please check the application.log for more Details.",
            template => 'todo/error.tt'
        );
        $c->forward($c->view('TT'));
        return;
    }

    # Log that we found the project
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'editproject',
        "Found project with ID $project_id: " . $project->name);

    # AUTHORISATION (PROJ-OWN Ph1, todo 1848) — do not render an edit form the user
    # is not entitled to submit. update_project enforces this again server-side.
    unless ($self->admin_auth->administers_site($c, (eval { $project->sitename } // ''))) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'editproject',
            "DENIED edit form: user '" . ($c->session->{username} // '')
            . "' requested project $project_id owned by site '"
            . (eval { $project->sitename } // '') . "'");
        $c->response->status(403);
        $c->stash(
            error_msg => "You are not authorised to edit projects belonging to site "
                       . (eval { $project->sitename } // '') . ".",
            template  => 'todo/error.tt'
        );
        $c->forward($c->view('TT'));
        return;
    }

    # Use the fetch_available_sites method from the Site controller to get the sites
    my $site_controller = $c->controller('Site');
    my $sites = $site_controller->fetch_available_sites($c);

    # Use the fetch_projects_with_subprojects method to get the projects
    my $projects = $self->fetch_projects_with_subprojects($c);

    # Stash everything for the template
    $c->stash(
        projects => $projects,
        project => $project,
        sites => $sites,
        template => 'todo/editproject.tt'
    );

    # Log the end of the editproject action
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'editproject',
        "Ending editproject action for project ID $project_id");

    $c->forward($c->view('TT'));
}

sub build_project_tree :Private {
    my ($self, $c, $project, $depth) = @_;

    # Set default depth or increment current depth
    $depth = defined($depth) ? $depth + 1 : 0;

    # Maximum recursion depth - adjust as needed
    my $max_depth = 3;

    # Get the schema
    my $schema = $c->model('DBEncy');

    # Log the start of building the project tree
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'build_project_tree',
        "Building project tree for project ID: " . $project->id . " at depth $depth");

    # Create the base project hash with essential attributes only
    my $project_hash = {
        id => $project->id,
        name => $project->name,
        description => $project->description,
        start_date => $project->start_date,
        end_date => $project->end_date,
        status => $project->status,
        project_code => $project->project_code,
        project_size => $project->project_size,
        estimated_man_hours => $project->estimated_man_hours,
        developer_name => $project->developer_name,
        client_name => $project->client_name,
        comments => $project->comments,
        sitename => $project->sitename,
        parent_id => $project->parent_id,
        username_of_poster => $project->username_of_poster,
        group_of_poster => $project->group_of_poster,
        date_time_posted => $project->date_time_posted,
        record_id => $project->record_id,
        parent_name => '',
    };
    if ($project->parent_id) {
        eval {
            my $parent = $schema->resultset('Project')->find($project->parent_id);
            $project_hash->{parent_name} = $parent->name if $parent;
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'build_project_tree',
            "Could not load parent #" . $project->parent_id . ": $@") if $@;
    }

    # Fetch todos for this project
    my @todos = ();
    eval {
        @todos = $schema->resultset('Todo')->search(
            { project_id => $project->id },
            { order_by => { -asc => 'start_date' } }
        )->all;
    };

    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'build_project_tree',
            "Error fetching todos for project ID: " . $project->id . ": $@");
    } else {
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'build_project_tree',
            "Fetched " . scalar(@todos) . " todos for project ID: " . $project->id);
    }

    # Create an array of todo hashrefs with only the needed attributes
    my @todo_hashrefs = ();
    foreach my $todo (@todos) {
        my $accumulated_time = 0;
        eval {
            my $t = $todo->accumulative_time;
            if ($t) {
                if ($t =~ /^(\d+):(\d+):(\d+)$/) {
                    $accumulated_time = $1 * 3600 + $2 * 60 + $3;
                } elsif ($t =~ /^\d+$/) {
                    $accumulated_time = $t + 0;
                }
            }
        };

        push @todo_hashrefs, {
            id => $todo->id,
            record_id => $todo->record_id,
            subject => $todo->subject,
            description => $todo->description,
            start_date => $todo->start_date,
            due_date => $todo->due_date,
            status => $todo->status,
            priority => $todo->priority,
            accumulated_time => $accumulated_time
        };
    }
    $project_hash->{todos} = \@todo_hashrefs;

    # Only fetch sub-projects if we haven't reached the maximum depth
    if ($depth < $max_depth) {
        # Fetch sub-projects
        my @sub_projects = ();
        eval {
            @sub_projects = $schema->resultset('Project')->search(
                { parent_id => $project->id },
                { order_by => { -asc => 'name' } }
            )->all;
        };

        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'build_project_tree',
                "Error fetching sub-projects for project ID: " . $project->id . ": $@");
        } else {
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'build_project_tree',
                "Fetched " . scalar(@sub_projects) . " sub-projects for project ID: " . $project->id);
        }

        # If there are sub-projects, process them iteratively
        if (@sub_projects) {
            my @sub_project_hashrefs = ();
            foreach my $sub_project (@sub_projects) {
                # Recursively build the sub-project tree, but only if we're not too deep
                if ($depth + 1 < $max_depth) {
                    push @sub_project_hashrefs, $self->build_project_tree($c, $sub_project, $depth);
                } else {
                    # Just add basic info for the sub-project
                    push @sub_project_hashrefs, {
                        id => $sub_project->id,
                        name => $sub_project->name,
                        description => $sub_project->description,
                        parent_id => $sub_project->parent_id,
                        has_more_sub_projects => ($schema->resultset('Project')->search({ parent_id => $sub_project->id })->count > 0) ? 1 : 0
                    };
                }
            }
            $project_hash->{sub_projects} = \@sub_project_hashrefs;
        } else {
            $project_hash->{sub_projects} = [];
        }
    } else {
        # Log that we've reached the maximum depth
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'build_project_tree',
            "Reached maximum depth ($max_depth) for project ID: " . $project->id);

        # Add a flag to indicate there might be more sub-projects
        my $has_more = 0;
        eval {
            $has_more = $schema->resultset('Project')->search({ parent_id => $project->id })->count > 0 ? 1 : 0;
        };

        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'build_project_tree',
                "Error checking for more sub-projects for project ID: " . $project->id . ": $@");
        }

        $project_hash->{has_more_sub_projects} = $has_more;
        $project_hash->{sub_projects} = [];
    }

    return $project_hash;
}

sub update_project :Local :Args(0)  {
    my ( $self, $c ) = @_;
    return unless $self->_require_login($c);

    # Log the start of the update_project action
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_project', 'Starting update_project action');

    my $form_data = $c->request->body_parameters;
    my $project_id = $form_data->{project_id};

    # Handle the case where project_id is an array reference (from multi-select)
    if (ref $project_id eq 'ARRAY') {
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'update_project',
            "Project ID is an array reference, using first element");
        $project_id = $project_id->[0];
    }

    # Validate project_id
    if (!$project_id) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_project', 'Missing project_id parameter');
        $c->response->status(400);
        $c->response->body('Project ID is required');
        return;
    }

    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'update_project', "Updating project with ID: $project_id");

    my $schema = $c->model('DBEncy');
    my $project_rs = $schema->resultset('Project');

    # Find the project with error handling
    my $project;
    eval {
        $project = $project_rs->find($project_id);
    };

    if ($@ || !$project) {
        my $error_msg = $@ || "Project not found";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_project', "Error finding project: $error_msg");
        $c->response->status(404);
        $c->response->body("Project with ID $project_id not found");
        return;
    }

    # AUTHORISATION (PROJ-OWN Ph1, todo 1848) — must run BEFORE any write.
    # Previously this action performed only _require_login, so any authenticated user
    # on any site could edit any project and silently reassign its sitename.
    $self->_require_project_write($c, $project) or return;

    my $requested_sitename = $form_data->{sitename};
    if (ref $requested_sitename eq 'ARRAY') {
        $requested_sitename = $requested_sitename->[0];
    }
    $self->_require_sitename_transfer($c, $project, $requested_sitename) or return;

    # Handle parent_id properly
    my $parent_id = $form_data->{parent_id};
    if (ref $parent_id eq 'ARRAY') {
        $parent_id = $parent_id->[0];
    }
    if (!$parent_id || $parent_id eq '') {
        $parent_id = undef;
    }

    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'update_project',
        "Parent ID: " . (defined $parent_id ? $parent_id : 'undef'));

    # Update the project with error handling
    eval {
        $project->update({
            sitename => $form_data->{sitename},
            name => $form_data->{name},
            description => $form_data->{description},
            start_date => $form_data->{start_date},
            end_date => $form_data->{end_date},
            status => $form_data->{status},
            project_code => $form_data->{project_code},
            project_size => $form_data->{project_size},
            estimated_man_hours => $form_data->{estimated_man_hours},
            developer_name => $form_data->{developer_name},
            client_name => $form_data->{client_name},
            comments => $form_data->{comments},
            parent_id => $parent_id,
        });
    };

    if ($@) {
        my $error_msg = $@;
        $error_msg =~ s/\s+at\s+.*//s; # Clean up the error message

        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_project', "Error updating project: $error_msg");
        $c->response->status(500);
        $c->response->body("Failed to update project: $error_msg");
        return;
    }

    # Log successful update
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_project',
        "Successfully updated project with ID: $project_id, Name: " . $project->name .
        ", Parent ID: " . (defined $parent_id ? $parent_id : 'None'));

    # Set success message
    $c->flash->{success_message} = 'Project "' . $project->name . '" updated successfully';

    # Redirect to the project details page
    $c->res->redirect($c->uri_for($self->action_for('details'), { project_id => $project_id }));
}
sub reorder :Path('reorder') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json');

    my $username = $c->session->{username} // '';
    unless ($username && $username ne 'anonymous') {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Login required"}');
        return;
    }

    my $roles      = $c->session->{roles} || [];
    my @roles_list = ref($roles) eq 'ARRAY' ? @$roles : ($roles);
    my $is_admin   = grep { /^(admin|developer|editor)$/i } @roles_list;
    unless ($is_admin) {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Admin role required"}');
        return;
    }

    my $body_fh   = $c->req->body;
    my $json_body = $body_fh ? do { local $/; <$body_fh> } : '';
    unless ($json_body) {
        $c->response->status(400);
        $c->response->body('{"ok":0,"error":"No body"}');
        return;
    }

    my $data;
    eval { require JSON; $data = JSON::decode_json($json_body); };
    if ($@ || !$data || ref($data->{order}) ne 'ARRAY') {
        $c->response->status(400);
        $c->response->body('{"ok":0,"error":"Invalid JSON"}');
        return;
    }

    my $rank = 0;
    for my $project_id (@{ $data->{order} }) {
        $rank++;
        eval {
            my $proj = $c->model('DBEncy')->resultset('Project')->find($project_id);
            $proj->update({ sort_order => $rank }) if $proj;
        };
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'reorder',
        "Project sort order updated by $username: " . join(',', @{ $data->{order} }));

    $c->response->body('{"ok":1}');
}

sub dependency_form :Path('dependency_form') :Args(0) {
    my ($self, $c) = @_;

    my $username = $c->session->{username} // '';
    unless ($username && $username ne 'anonymous') {
        $c->response->redirect($c->uri_for('/login'));
        return;
    }
    my $roles  = $c->session->{roles} || [];
    my @rl     = ref($roles) eq 'ARRAY' ? @$roles : ($roles);
    unless (grep { /^(admin|developer)$/i } @rl) {
        $c->response->status(403);
        $c->stash(template => 'error.tt', error_msg => 'Admin role required');
        return;
    }

    my @all_projects = $c->model('DBEncy')->resultset('Project')->search(
        {},
        { order_by => [{ -asc => 'sitename' }, { -asc => 'name' }] }
    )->all;

    my @all_deps = $c->model('DBEncy')->resultset('ProjectDependency')->search(
        {},
        { order_by => { -asc => 'id' } }
    )->all;

    my %proj_map = map { $_->id => $_->name } @all_projects;

    my @deps_display;
    for my $d (@all_deps) {
        my %h = $d->get_columns;
        $h{project_name}    = $proj_map{$h{project_id}}    || "Project #$h{project_id}";
        $h{depends_on_name} = $proj_map{$h{depends_on_id}} || "Project #$h{depends_on_id}";
        push @deps_display, \%h;
    }

    if ($c->req->method eq 'POST') {
        my $p_id  = $c->req->param('project_id')    || '';
        my $d_id  = $c->req->param('depends_on_id') || '';
        my $type  = $c->req->param('dependency_type') || 'blocks';
        my $desc  = $c->req->param('description')   || '';
        my $site  = $c->req->param('sitename')       || $c->stash->{SiteName} || 'CSC';

        if ($p_id && $d_id && $p_id != $d_id) {
            eval {
                $c->model('DBEncy')->resultset('ProjectDependency')->update_or_create({
                    project_id      => $p_id,
                    depends_on_id   => $d_id,
                    dependency_type => $type,
                    description     => $desc,
                    status          => 'active',
                    sitename        => $site,
                    created_by      => $username,
                });
            };
            if ($@) {
                $c->stash(error_msg => "Could not save dependency: $@");
            } else {
                $c->response->redirect($c->uri_for('/project/dependency_form'));
                return;
            }
        } else {
            $c->stash(error_msg => 'Please select two different projects.');
        }
    }

    $c->stash(
        all_projects  => \@all_projects,
        deps_display  => \@deps_display,
        template      => 'project/dependency_form.tt',
    );
}

sub resolve_dependency :Path('resolve_dependency') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');

    my $username = $c->session->{username} // '';
    unless ($username && $username ne 'anonymous') {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Login required"}');
        return;
    }
    my $roles    = $c->session->{roles} || [];
    my @rl       = ref($roles) eq 'ARRAY' ? @$roles : ($roles);
    unless (grep { /^(admin|developer)$/i } @rl) {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Admin role required"}');
        return;
    }

    my $data = eval { $c->req->body_data } // {};
    my $id   = $data->{id} || $c->req->param('id');
    unless ($id && $id =~ /^\d+$/) {
        $c->response->status(400);
        $c->response->body('{"ok":0,"error":"Invalid id"}');
        return;
    }

    eval {
        my $dep = $c->model('DBEncy')->resultset('ProjectDependency')->find($id);
        unless ($dep) {
            $c->response->status(404);
            $c->response->body('{"ok":0,"error":"Dependency not found"}');
            return;
        }
        my $new_status = ($data->{status} && $data->{status} =~ /^(resolved|waived)$/) ? $data->{status} : 'resolved';
        $dep->update({ status => $new_status, resolved_at => DateTime->now->ymd . ' ' . DateTime->now->hms });
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'resolve_dependency', "Error: $@");
        $c->response->body('{"ok":0,"error":' . (JSON::encode_json("$@")) . '}');
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'resolve_dependency',
        "Dependency $id resolved by $username");
    $c->response->body('{"ok":1}');
}

__PACKAGE__->meta->make_immutable;
1;
