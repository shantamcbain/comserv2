package Comserv::Controller::HelpDesk;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use Comserv::Util::Logging;
use Comserv::Util::AppTime;
use Comserv::Util::HelpDeskWebhook;
use POSIX qw(strftime);
use Try::Tiny;
use JSON ();

BEGIN { extends 'Catalyst::Controller'; }

# Set the namespace for this controller
__PACKAGE__->config(namespace => 'HelpDesk');

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

=head1 NAME

Comserv::Controller::HelpDesk - HelpDesk Controller for Comserv

=head1 DESCRIPTION

Controller for the HelpDesk functionality using the chained dispatch system.

=head1 METHODS

=cut

=head2 auto

Common setup for all HelpDesk actions

=cut

sub auto :Private {
    my ($self, $c) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'auto',
        "HelpDesk controller auto method called");

    # Tab icon: green HD badge (legacy public HelpDesk / zenflow :4013).
    # page_favicon is highest priority in Header.tt.
    $c->stash->{page_favicon} = '/favicon/helpdesk'
        unless $c->stash->{page_favicon};

    # Initialize debug_msg array if it doesn't exist
    $c->stash->{debug_msg} = [] unless ref($c->stash->{debug_msg}) eq 'ARRAY';

    # Add the debug message to the array
    push @{$c->stash->{debug_msg}}, "HelpDesk controller loaded successfully";

    return 1; # Allow the request to proceed
}

=head2 base

Base method for chained actions

=cut

sub base :Chained('/') :PathPart('HelpDesk') :CaptureArgs(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'base', 
        "Starting HelpDesk base action");
    
    $c->stash(
        section       => 'helpdesk',
        site_favicon  => '/favicon/helpdesk',
        css_view_name => '/static/css/helpdesk.css',
    );
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'base', 
        "Completed HelpDesk base action");
}

=head2 index

Main HelpDesk page - endpoint of the chain

=cut

sub index :Chained('base') :PathPart('') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', 
        "Starting HelpDesk index action");
    
    my $is_staff = $self->_is_staff($c);
    $c->stash(
        template => 'CSC/HelpDesk.tt',
        is_staff => $is_staff,
    );
    
    # Push debug message to stash
    push @{$c->stash->{debug_msg}}, "HelpDesk index action executed";
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', 
        "Completed HelpDesk index action");
    
    # Explicitly forward to the TT view
    $c->forward($c->view('TT'));
}

=head2 ticket_base

Base for all ticket-related actions

=cut

sub ticket_base :Chained('base') :PathPart('ticket') :CaptureArgs(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_base', 
        "Starting ticket_base action");
    
    # Common setup for all ticket pages
    $c->stash(subsection => 'ticket');
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_base', 
        "Completed ticket_base action");
}

=head2 ticket_new

Create new ticket page

=cut

sub ticket_new :Chained('ticket_base') :PathPart('new') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_new',
        "Starting ticket_new action");

    my ($num1, $num2) = $self->_issue_math_challenge($c);

    $c->stash(
        template        => 'CSC/HelpDesk/new_ticket.tt',
        title           => 'Create New Support Ticket',
        math_a          => $num1,
        math_b          => $num2,
        num1            => $num1,
        num2            => $num2,
        is_public_guest => $self->_is_public_guest($c) ? 1 : 0,
    );

    # Push debug message to stash
    push @{$c->stash->{debug_msg}}, "New ticket form loaded";

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_new',
        "Completed ticket_new action");

    # Explicitly forward to the TT view
    $c->forward($c->view('TT'));
}

=head2 ticket_status

View ticket status page

=cut

sub ticket_status :Chained('ticket_base') :PathPart('status') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_status', 
        "Starting ticket_status action");
    
    $c->stash(
        template => 'CSC/HelpDesk/ticket_status.tt',
        title => 'View Ticket Status'
    );
    
    # Push debug message to stash
    push @{$c->stash->{debug_msg}}, "Ticket status page loaded";
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_status', 
        "Completed ticket_status action");
    
    # Explicitly forward to the TT view
    $c->forward($c->view('TT'));
}

=head2 kb

Knowledge Base page

=cut

sub kb :Chained('base') :PathPart('kb') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'kb', 
        "Starting kb action");
    
    $c->stash(
        template => 'CSC/HelpDesk/kb.tt',
        title => 'Knowledge Base'
    );
    
    # Push debug message to stash
    push @{$c->stash->{debug_msg}}, "Knowledge Base loaded";
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'kb', 
        "Completed kb action");
    
    # Explicitly forward to the TT view
    $c->forward($c->view('TT'));
}

=head2 linux_commands

Linux Commands Reference page

=cut

sub linux_commands :Chained('base') :PathPart('kb/linux_commands') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'linux_commands', 
        "Starting linux_commands action");
    
    # Include CSS and JavaScript enhancements
    $c->stash(
        template => 'CSC/HelpDesk/linux_commands.tt',
        title => 'Linux Commands Reference',
        additional_css => ['/static/css/linux_commands.css'],
        additional_js => ['/static/js/linux_commands.js']
    );
    
    # Push debug message to stash
    push @{$c->stash->{debug_msg}}, "Linux Commands Reference loaded with enhancements";
    push @{$c->stash->{success_msg}}, "Command reference enhanced with copy-to-clipboard functionality";
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'linux_commands', 
        "Completed linux_commands action with CSS and JS enhancements");
    
    # Explicitly forward to the TT view
    $c->forward($c->view('TT'));
}

=head2 contact

Contact Support page

=cut

sub contact :Chained('base') :PathPart('contact') :Args(0) {
    my ($self, $c) = @_;

    # POST lands here (form action /HelpDesk/contact). A separate contact/send
    # PathPart never reliably beat the HelpDesk default catch-all.
    if (uc($c->req->method || '') eq 'POST') {
        return $self->_process_contact_post($c);
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'contact',
        "Starting contact action");

    my ($num1, $num2) = $self->_issue_math_challenge($c);

    $c->stash(
        template        => 'CSC/HelpDesk/contact.tt',
        title           => 'Contact Support',
        math_a => $num1, num1 => $num1,
        math_b => $num2, num2 => $num2,
        is_public_guest => $self->_is_public_guest($c) ? 1 : 0,
    );

    # Push debug message to stash
    push @{$c->stash->{debug_msg}}, "Contact Support page loaded";

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'contact',
        "Completed contact action");

    # Explicitly forward to the TT view
    $c->forward($c->view('TT'));
}

=head2 contact_send

Compatibility alias: /HelpDesk/contact/send → same POST processor.

=cut

sub contact_send :Chained('base') :PathPart('contact') :Args(1) {
    my ($self, $c, $arg) = @_;
    if (defined $arg && $arg eq 'send' && uc($c->req->method || '') eq 'POST') {
        return $self->_process_contact_post($c);
    }
    $c->res->redirect($c->uri_for($self->action_for('contact')));
}

sub _process_contact_post {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'contact_send',
        "Processing contact form submission");

    require Comserv::Util::SpamGuard;
    my $SG = 'Comserv::Util::SpamGuard';
    # Header-injection guard (CSC-20261012-0420): these three go into the mail
    # subject/body header lines, so CR/LF and control chars are stripped.
    my $name    = $SG->clean_header($c->req->params->{name}    // '', 120);
    my $email   = $SG->clean_header($c->req->params->{email}   // '', 254);
    my $subject = $SG->clean_header($c->req->params->{subject} // '', 200);
    my $message = $c->req->params->{message} || '';

    # Content is scored below (quarantine) instead of hard-rejected, same as tickets.
    my $spam_err = $self->_spam_guard_fail($c, 'contact_send', $subject, $message,
        skip_content => $self->_hs_cfg($c, 'quarantine_enabled') ? 1 : 0);
    if (!$spam_err && length $email && !$SG->valid_email($email)) {
        $spam_err = 'Please enter a valid email address.';
        $c->stash->{hd_error_field} = 'email';
    }
    if ($spam_err) {
        my ($n1, $n2) = $self->_issue_math_challenge($c);
        $c->stash(
            template        => 'CSC/HelpDesk/contact.tt',
            error_msg       => $spam_err,
            title           => 'Contact Support',
            math_a => $n1, num1 => $n1,
            math_b => $n2, num2 => $n2,
            is_public_guest => $self->_is_public_guest($c) ? 1 : 0,
        );
        $c->forward($c->view('TT'));
        return;
    }

    unless ($name && $email && $subject && $message) {
        my ($n1, $n2) = $self->_issue_math_challenge($c);
        $c->stash(
            template        => 'CSC/HelpDesk/contact.tt',
            error_msg       => 'All fields are required.',
            hd_error_field  => (!$name ? 'name' : !$email ? 'email' : !$subject ? 'subject' : 'message'),
            title           => 'Contact Support',
            math_a => $n1, num1 => $n1,
            math_b => $n2, num2 => $n2,
            is_public_guest => $self->_is_public_guest($c) ? 1 : 0,
        );
        $c->forward($c->view('TT'));
        return;
    }

    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';

    # Shared spam guard: spam is kept as a quarantined HelpDesk ticket (staff can
    # review/release it at /HelpDesk/admin/quarantine) and is NOT emailed.
    my $is_guest = $self->_is_public_guest($c);
    my $v = $SG->verdict(subject => $subject, body => $message, email => $email,
                         guest => $is_guest, threshold => $self->_hs_cfg($c, 'quarantine_threshold'));
    $self->_apply_learned_spam($c, $v, $subject, $message, $self->_hs_cfg($c, 'quarantine_threshold'));
    my $quarantine = $v->{quarantine};
    $quarantine = 1 if !$self->_hs_cfg($c, 'quarantine_enabled') && $SG->looks_like_spam($subject, $message);
    if ($quarantine) {
        my $ok = eval {
            my $tn = uc($site_name) . '-' . Comserv::Util::AppTime->today_utc_ymd_compact . '-' . sprintf('%04d', int(rand(9999)) + 1);
            $c->model('DBEncy')->schema->resultset('SupportTicket')->create({
                ticket_number => $tn,
                site_name     => $site_name,
                user_id       => $c->session->{user_id} || undef,
                username      => $c->session->{username} || 'guest',
                email         => $email,
                subject       => $subject,
                description   => $message,
                category      => 'contact',
                priority      => 'low',
                status        => 'quarantine',
                created_at    => Comserv::Util::AppTime->now_utc,
                metadata      => $self->_build_ticket_metadata($c,
                    entry_path => 'contact_form', contact_name => $name,
                    spam_score => $v->{score}, spam_reasons => $v->{reasons}, quarantine => 1),
            });
            1;
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'contact_send',
            "Contact message quarantined (no email) score=$v->{score} (" . join(',', @{ $v->{reasons} })
            . ") ip=" . ($self->_client_ip($c) // '') . ($ok ? '' : ' store_failed=' . substr($@ // '', 0, 150)));
        $self->_record_public_submit($c) if $is_guest;
        $self->_hs_ip_rate_record($c) if $is_guest;
        my ($n1, $n2) = $self->_issue_math_challenge($c);
        $c->stash(
            template        => 'CSC/HelpDesk/contact.tt',
            success_msg     => 'Your message has been sent. We will respond within 24 hours.',
            title           => 'Contact Support',
            math_a => $n1, num1 => $n1,
            math_b => $n2, num2 => $n2,
            is_public_guest => $is_guest ? 1 : 0,
        );
        $c->forward($c->view('TT'));
        return;
    }

    try {
        $self->_notify_contact_admins($c,
            site_name => $site_name,
            subject   => "[HelpDesk] Contact form: $subject",
            body      => "A new contact form message has been submitted on $site_name.\n\n"
                       . "From:     $name <$email>\n"
                       . "Subject:  $subject\n\n"
                       . "Message:\n$message\n",
        );
        $self->_record_public_submit($c) if $self->_is_public_guest($c);
        $self->_hs_ip_rate_record($c) if $self->_is_public_guest($c);
        my ($n1, $n2) = $self->_issue_math_challenge($c);
        $c->stash(
            template        => 'CSC/HelpDesk/contact.tt',
            success_msg     => 'Your message has been sent. We will respond within 24 hours.',
            title           => 'Contact Support',
            math_a => $n1, num1 => $n1,
            math_b => $n2, num2 => $n2,
            is_public_guest => $self->_is_public_guest($c) ? 1 : 0,
        );
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'contact_send',
            "Error sending contact form: $_");
        my ($n1, $n2) = $self->_issue_math_challenge($c);
        $c->stash(
            template        => 'CSC/HelpDesk/contact.tt',
            error_msg       => 'There was an error sending your message. Please try again.',
            title           => 'Contact Support',
            math_a => $n1, num1 => $n1,
            math_b => $n2, num2 => $n2,
            is_public_guest => $self->_is_public_guest($c) ? 1 : 0,
        );
    };

    $c->forward($c->view('TT'));
}

=head2 admin

Admin page for HelpDesk management

=cut

sub _is_staff {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles};
    return 0 unless $roles;
    return ref($roles) eq 'ARRAY'
        ? (grep { my $r = lc($_ // q{}); $r =~ s/^\s+|\s+$//g; $r eq q{admin} || $r eq q{helpdesk} } @$roles) ? 1 : 0
        : ($roles =~ /\b(?:admin|helpdesk)\b/i ? 1 : 0);
}

sub _require_admin {
    my ($self, $c) = @_;
    my $is_staff = $self->_is_staff($c);
    unless ($is_staff) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_require_admin',
            "Unauthorized HelpDesk admin access by: " . ($c->session->{username} || 'Guest'));
        $c->stash->{error_msg} = "You don't have permission to access the HelpDesk admin area.";
        $c->detach('index');
    }
    return $is_staff;
}

sub admin :Chained('base') :PathPart('admin') :Args(0) {
    my ($self, $c) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin', "Starting admin action");
    $self->_require_admin($c);
    $c->stash(
        template => 'CSC/HelpDesk/admin.tt',
        title    => 'HelpDesk Administration',
    );
    push @{$c->stash->{debug_msg}}, "HelpDesk admin page loaded";
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin', "Completed admin action");
    $c->forward($c->view('TT'));
}


=head2 admin_settings

GET/POST /HelpDesk/admin/settings — admin-configurable Grok webhook URL + auth key.

=cut

sub admin_settings :Chained('base') :PathPart('admin/settings') :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_require_admin($c);

    my $site_id = 1;  # shared HelpDesk defaults live on CSC

    if (uc($c->req->method // '') eq 'POST') {
        my $url  = $c->req->params->{helpdesk_webhook_url}  // '';
        my $auth = $c->req->params->{helpdesk_webhook_auth} // '';
        $url  =~ s/^\s+|\s+$//g;
        $auth =~ s/^\s+|\s+$//g;
        eval {
            Comserv::Util::HelpDeskWebhook->save_config($c,
                site_id => $site_id,
                url     => $url,
                auth    => $auth,
            );
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'admin_settings',
                "Failed saving webhook config: $@");
            $c->flash->{error_msg} = 'Failed to save webhook settings: ' . $@;
        } else {
            $c->flash->{success_msg} = 'HelpDesk webhook settings saved.'
                . ($url ? '' : ' (URL empty — webhook disabled)');
        }
        $c->res->redirect($c->uri_for('/HelpDesk/admin/settings'));
        return;
    }

    my $cfg = Comserv::Util::HelpDeskWebhook->resolve_config($c);
    # Prefer DB values for the form (env still overrides at send time)
    my ($db_url, $db_auth) = ('', '');
    eval {
        my $rs = $c->model('DBEncy')->resultset('SiteConfig');
        my $u = $rs->find({ site_id => $site_id, config_key => 'helpdesk_webhook_url' });
        my $a = $rs->find({ site_id => $site_id, config_key => 'helpdesk_webhook_auth' });
        $db_url  = $u ? ($u->config_value // '') : '';
        $db_auth = $a ? ($a->config_value // '') : '';
    };

    $c->stash(
        template          => 'CSC/HelpDesk/admin_settings.tt',
        title             => 'HelpDesk System Settings',
        webhook_url       => $db_url,
        webhook_auth      => $db_auth,
        webhook_url_effective  => $cfg->{url}  || '',
        webhook_auth_configured => ($cfg->{auth} && $cfg->{auth} =~ /\S/) ? 1 : 0,
        env_overrides_url => (defined $ENV{HELPDESK_WEBHOOK_URL} && $ENV{HELPDESK_WEBHOOK_URL} =~ /\S/) ? 1 : 0,
    );
    $c->forward($c->view('TT'));
}

=head2 api_mail_ingest_notify

POST /HelpDesk/api/mail_ingest_notify — called by mail→ticket ingest bridges.
JSON or form: ticket_number (required). Fires ticket.mail_ingested webhook.
Staff/API local only (same soft-fail semantics).

=cut

sub api_mail_ingest_notify :Chained('base') :PathPart('api/mail_ingest_notify') :Args(0) {
    my ($self, $c) = @_;

    # Allow staff session OR localhost (mail cron bridges)
    my $addr = $c->req->address // '';
    my $is_local = ($addr eq '127.0.0.1' || $addr eq '::1' || $addr =~ /^192\.168\.1\./);
    unless ($is_local || $self->_is_staff($c)) {
        $c->res->status(403);
        $c->res->content_type('application/json');
        $c->res->body(JSON->new->encode({ success => 0, error => 'forbidden' }));
        return;
    }

    my $ticket_number = $c->req->params->{ticket_number} || '';
    if (!$ticket_number && $c->req->body) {
        eval {
            my $body = $c->req->body;
            my $raw = '';
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                $raw = do { local $/; <$body> };
            } else {
                $raw = "$body";
            }
            my $data = JSON->new->decode($raw) if $raw;
            $ticket_number = $data->{ticket_number} || $data->{ticket_id} || '' if $data;
        };
    }

    unless ($ticket_number) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON->new->encode({ success => 0, error => 'ticket_number required' }));
        return;
    }

    my $ticket;
    eval {
        $ticket = $c->model('DBEncy')->schema->resultset('SupportTicket')
            ->find({ ticket_number => $ticket_number });
    };
    unless ($ticket) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(JSON->new->encode({ success => 0, error => 'ticket not found' }));
        return;
    }

    $self->_fire_ticket_webhook($c,
        event  => 'ticket.mail_ingested',
        change => 'mail',
        ticket => $ticket,
    );

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(JSON->new->encode({
        success       => 1,
        ticket_number => $ticket->ticket_number,
        event         => 'ticket.mail_ingested',
    }));
}

sub admin_tickets :Chained('base') :PathPart('admin/tickets') :Args(0) {
    my ($self, $c) = @_;
    $self->_require_admin($c);
    $self->_load_admin_tickets($c, undef, 'All Tickets');
}

sub admin_tickets_open :Chained('base') :PathPart('admin/tickets/open') :Args(0) {
    my ($self, $c) = @_;
    $self->_require_admin($c);
    $self->_load_admin_tickets($c, 'open', 'Open Tickets');
}

sub admin_tickets_closed :Chained('base') :PathPart('admin/tickets/closed') :Args(0) {
    my ($self, $c) = @_;
    $self->_require_admin($c);
    $self->_load_admin_tickets($c, 'closed', 'Closed Tickets');
}

sub admin_tickets_resolved :Chained('base') :PathPart('admin/tickets/resolved') :Args(0) {
    my ($self, $c) = @_;
    $self->_require_admin($c);
    $self->_load_admin_tickets($c, 'resolved', 'Resolved Tickets');
}

sub _load_admin_tickets {
    my ($self, $c, $status_filter, $title) = @_;

    my $site_name  = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';
    my $roles      = $c->session->{roles} || [];
    my @roles_list = ref $roles eq 'ARRAY' ? @$roles : split /,\s*/, $roles;
    my $is_csc     = (lc($site_name) eq 'csc')
                  || (grep { lc($_) eq 'admin' || lc($_) eq 'helpdesk' } @roles_list
                      && lc($c->session->{SiteName} || '') eq 'csc');

    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_load_admin_tickets',
        "Loading admin tickets: filter=" . ($status_filter || 'all')
        . " site=$site_name is_csc=" . ($is_csc ? 'yes' : 'no'));

    $self->_auto_close_stale_tickets($c);

    try {
        my $schema = $c->model('DBEncy')->schema;
        my %search;
        $search{site_name} = $site_name unless $is_csc;
        if ($status_filter && $status_filter eq 'open') {
            $search{status} = [qw(open in_progress awaiting_response)];
        } elsif ($status_filter) {
            $search{status} = $status_filter;
        }

        my @tickets = $schema->resultset('SupportTicket')->search(
            \%search,
            { order_by => { -desc => 'created_at' }, rows => 100 }
        )->all;

        $c->stash(
            template      => 'CSC/HelpDesk/admin_tickets.tt',
            tickets       => \@tickets,
            title         => $title,
            is_admin_view => 1,
            status_filter => $status_filter || 'all',
        );
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_load_admin_tickets',
            "Error loading admin tickets: $_");
        $c->stash(
            template  => 'CSC/HelpDesk/admin_tickets.tt',
            tickets   => [],
            title     => $title,
            error_msg => 'Error loading tickets.',
        );
    };

    $c->forward($c->view('TT'));
}

=head2 submit_ticket

Process ticket form submission and save to database

=cut

sub submit_ticket :Chained('ticket_base') :PathPart('submit') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'submit_ticket',
        "Processing ticket submission");

    my $subject     = $c->req->params->{subject}     || '';
    my $description = $c->req->params->{description} || '';
    my $category    = $self->_normalize_public_category($c, $c->req->params->{category});
    my $priority    = $self->_normalize_public_priority($c, $c->req->params->{priority});
    my $email       = $c->req->params->{email}       || $c->session->{email} || '';

    my $spam_err = $self->_spam_guard_fail($c, 'submit_ticket', $subject, $description,
        skip_content => $self->_hs_cfg($c, 'quarantine_enabled') ? 1 : 0);
    if ($spam_err) {
        my ($n1, $n2) = $self->_issue_math_challenge($c);
        $c->stash(
            template      => 'CSC/HelpDesk/new_ticket.tt',
            error_msg     => $spam_err,
            title         => 'Create New Support Ticket',
            math_a => $n1, num1 => $n1,
            math_b => $n2, num2 => $n2,
            is_public_guest => $self->_is_public_guest($c) ? 1 : 0,
        );
        $c->forward($c->view('TT'));
        return;
    }

    # CSC-20260928-9565: guests must give a valid contact email (server-side check).
    $email =~ s/^\s+|\s+$//g;
    my $guest_name = $c->req->params->{guest_name} // '';
    $guest_name =~ s/^\s+|\s+$//g;
    $guest_name = substr($guest_name, 0, 100);
    if (!$c->session->{user_id} && $email !~ /^[^\s\@]+\@[^\s\@]+\.[^\s\@]+$/) {
        my ($n1, $n2) = $self->_issue_math_challenge($c);
        $c->stash(
            template      => 'CSC/HelpDesk/new_ticket.tt',
            error_msg     => 'Please enter a valid email address so we can reply to your ticket.',
            hd_error_field => 'email',
            title         => 'Create New Support Ticket',
            math_a => $n1, num1 => $n1,
            math_b => $n2, num2 => $n2,
            is_public_guest => $self->_is_public_guest($c) ? 1 : 0,
            guest_name => $guest_name, guest_email_in => $email,
        );
        $c->forward($c->view('TT'));
        return;
    }

    unless ($subject && $description) {
        my ($n1, $n2) = $self->_issue_math_challenge($c);
        $c->stash(
            template      => 'CSC/HelpDesk/new_ticket.tt',
            error_msg     => 'Subject and description are required.',
            hd_error_field => ($subject ? 'description' : 'subject'),
            title         => 'Create New Support Ticket',
            math_a => $n1, num1 => $n1,
            math_b => $n2, num2 => $n2,
            is_public_guest => $self->_is_public_guest($c) ? 1 : 0,
        );
        $c->forward($c->view('TT'));
        return;
    }

    my $user_id   = $c->session->{user_id} || undef;
    my $username  = $c->session->{username} || 'guest';
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';

    my $is_guest_submit = $self->_is_public_guest($c);
    my ($spam_score, $spam_reasons) = $self->_spam_score($subject, $description, $email, $is_guest_submit);
    my $threshold  = $self->_hs_cfg($c, 'quarantine_threshold');
    ($spam_score, $spam_reasons) = $self->_apply_learned_spam_score($c, $spam_score, $spam_reasons,
        $subject, $description, $threshold);
    my $classifier;
    if ($is_guest_submit && $self->_hs_cfg($c, 'classifier_enabled')
        && $spam_score >= $self->_hs_cfg($c, 'classifier_min_score') && $spam_score < $threshold) {
        $classifier = $self->_hs_classify($c, $subject, $description);
        push @$spam_reasons, 'classifier=' . ($classifier // 'unavailable');
    }
    my $quarantine = $self->_hs_cfg($c, 'quarantine_enabled')
        && ($spam_score >= $threshold || (($classifier // '') eq 'spam')) ? 1 : 0;
    # Quarantine disabled: keep the old hard reject for known spam patterns.
    if (!$self->_hs_cfg($c, 'quarantine_enabled') && $self->_looks_like_spam_content($subject, $description)) {
        my ($n1, $n2) = $self->_issue_math_challenge($c);
        $c->stash(template => 'CSC/HelpDesk/new_ticket.tt', title => 'Create New Support Ticket',
            error_msg => 'Your message was blocked by our spam filter.',
            math_a => $n1, num1 => $n1, math_b => $n2, num2 => $n2, is_public_guest => $is_guest_submit ? 1 : 0);
        $c->forward($c->view('TT'));
        return;
    }

    my $ticket_number = uc($site_name) . '-' . Comserv::Util::AppTime->today_utc_ymd_compact . '-' . sprintf('%04d', int(rand(9999)) + 1);

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->create({
            ticket_number => $ticket_number,
            site_name     => $site_name,
            user_id       => $user_id,
            username      => $username,
            email         => $email,
            subject       => $subject,
            description   => $description,
            category      => $category,
            priority      => $priority,
            status        => $quarantine ? 'quarantine' : 'open',
            created_at    => Comserv::Util::AppTime->now_utc,
            metadata      => $self->_build_ticket_metadata($c,
                entry_path   => 'web_form',
                (length $guest_name ? (contact_name => $guest_name) : ()),
                spam_score   => $spam_score,
                spam_reasons => $spam_reasons,
                quarantine   => $quarantine,
                ($classifier ? (classifier => $classifier) : ())),
        });


        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'submit_ticket',
            "Ticket created: " . $ticket->ticket_number . " (id=" . $ticket->id . ")");

        $self->_record_public_submit($c) if $self->_is_public_guest($c);
        $self->_hs_ip_rate_record($c) if $self->_is_public_guest($c);

        if ($quarantine) {
            # Quarantined: no admin email, no webhook, no customer mail. Same thank-you page.
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'submit_ticket',
                "Ticket quarantined: " . $ticket->ticket_number . " score=$spam_score ("
                . join(',', @$spam_reasons) . ") ip=" . ($self->_client_ip($c) // ''));
            $c->stash(template => 'CSC/HelpDesk/ticket_submitted.tt', ticket => $ticket,
                      ticket_number => $ticket->ticket_number, title => 'Ticket Submitted');
            $c->forward($c->view('TT'));
            return;
        }

        my $view_url = $c->uri_for('/HelpDesk/ticket/view/' . $ticket->ticket_number);
        $self->_notify_site_admins($c,
            ticket  => $ticket,
            subject => "[HelpDesk] New ticket " . $ticket->ticket_number . ": " . $ticket->subject,
            body    => "A new support ticket has been submitted on $site_name.\n\n"
                     . "Ticket:   " . $ticket->ticket_number . "\n"
                     . "Subject:  " . $ticket->subject . "\n"
                     . "Category: " . ($ticket->category || 'other') . "\n"
                     . "Priority: " . ($ticket->priority || 'medium') . "\n"
                     . "From:     " . ($ticket->username || $ticket->email || 'Guest') . "\n\n"
                     . "Description:\n" . $ticket->description . "\n\n"
                     . "View ticket: $view_url\n"
                     . "Open queue:  " . $c->uri_for('/HelpDesk/admin/tickets/open'),
            event   => 'submit_ticket',
        );

        $self->_fire_ticket_webhook($c,
            event  => 'ticket.created',
            change => 'created',
            ticket => $ticket,
        );

        $c->stash(
            template      => 'CSC/HelpDesk/ticket_submitted.tt',
            ticket        => $ticket,
            ticket_number => $ticket->ticket_number,
            title         => 'Ticket Submitted',
        );
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'submit_ticket',
            "Error creating ticket: $_");
        $c->stash(
            template  => 'CSC/HelpDesk/new_ticket.tt',
            error_msg => 'There was an error submitting your ticket. Please try again.',
            title     => 'Create New Support Ticket',
        );
    };

    $c->forward($c->view('TT'));
}

=head2 view_ticket

View a single ticket by its ticket_number

=cut

sub view_ticket :Chained('ticket_base') :PathPart('view') :Args(1) {
    my ($self, $c, $ticket_number) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'view_ticket',
        "Viewing ticket: $ticket_number");

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number });

        unless ($ticket) {
            $c->stash(
                template  => 'CSC/HelpDesk/ticket_status.tt',
                error_msg => "Ticket '$ticket_number' not found.",
                tickets   => [],
            );
            $c->forward($c->view('TT'));
            return;
        }

        my $user_id  = $c->session->{user_id} || 0;
        my $is_admin = $self->_is_staff($c);

        unless ($is_admin || ($ticket->user_id && $ticket->user_id == $user_id)) {
            $c->stash(
                template  => 'CSC/HelpDesk/ticket_status.tt',
                error_msg => 'You do not have permission to view this ticket.',
                tickets   => [],
            );
            $c->forward($c->view('TT'));
            return;
        }

        my @messages;
        eval { @messages = $ticket->messages->all };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'view_ticket',
                "Could not load ticket messages: $@");
        }

        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'view_ticket',
            "Loaded " . scalar(@messages) . " messages for ticket $ticket_number");

        my $success_msg = $c->flash->{success_msg} || '';
        my $created_todo_id = $c->flash->{created_todo_id} || '';
        if ($is_admin && $created_todo_id) {
            $success_msg = 'Todo #' . $created_todo_id . ' created. ' .
                '<a href="/todo/details?record_id=' . $created_todo_id . '">View/edit todo</a>';
        } elsif ($created_todo_id) {
            $success_msg = 'A todo has been created for this ticket.';
        }

        # Per-ticket email control for spam / no-notification cases
        my $emails_disabled = 0;
        if ($ticket->metadata) {
            my $meta = eval { JSON->new->decode($ticket->metadata) } || {};
            $emails_disabled = $meta->{emails_disabled} ? 1 : 0;
        }

        my $spam_feedback;
        if ($is_admin && $ticket->metadata) {
            my $meta = eval { JSON->new->decode($ticket->metadata) } || {};
            $spam_feedback = $meta->{spam_feedback} if ref $meta->{spam_feedback} eq 'HASH';
            $spam_feedback = { %$spam_feedback, at => $self->_hs_epoch_to_utc($spam_feedback->{at}) } if $spam_feedback;
        }

        my $staff_username = $c->session->{username} || '';
        my $staff_display  = ($c->session->{first_name} || $c->session->{firstname} || '') . ' ' . ($c->session->{last_name} || $c->session->{lastname} || '');
        $staff_display     = $staff_username unless $staff_display =~ /\S/;

        $c->stash(
            template          => 'CSC/HelpDesk/ticket_view.tt',
            ticket            => $ticket,
            messages          => \@messages,
            is_staff          => $is_admin,
            title             => 'Ticket: ' . $ticket_number,
            success_msg       => $success_msg,
            error_msg         => $c->flash->{error_msg}   || '',
            emails_disabled   => $emails_disabled,
            spam_feedback     => $spam_feedback,
            guest_email       => $ticket->email || '',
            staff_username    => $staff_username,
            staff_display     => $staff_display,
        );
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'view_ticket',
            "Error viewing ticket: $_");
        $c->stash(
            template  => 'CSC/HelpDesk/ticket_status.tt',
            error_msg => 'Error retrieving ticket.',
            tickets   => [],
        );
    };

    $c->forward($c->view('TT'));
}

=head2 ticket_reply

Add a reply message to a ticket and email the other party

=cut

sub ticket_reply :Chained('ticket_base') :PathPart('reply') :Args(1) {
    my ($self, $c, $ticket_number) = @_;

    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'ticket_reply',
        "ticket_reply called: method=" . $c->req->method . " ticket=$ticket_number");

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $body_text = $c->req->params->{reply_body} || '';
    unless ($body_text) {
        $c->flash->{error_msg} = 'Reply body cannot be empty.';
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $is_staff     = $self->_is_staff($c);
    my $sender_name  = ($c->session->{first_name} || $c->session->{firstname} || '') . ' ' . ($c->session->{last_name} || $c->session->{lastname} || '');
    $sender_name     = $c->session->{username} || 'Anonymous' unless $sender_name =~ /\S/;
    my $sender_email = $c->session->{email} || '';
    my $sender_type  = $is_staff ? 'staff' : 'user';
    my $site_name    = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number });

        unless ($ticket) {
            $c->stash(error_msg => "Ticket not found.", template => 'CSC/HelpDesk/ticket_status.tt', tickets => []);
            $c->forward($c->view('TT'));
            return;
        }

        my $user_id = $c->session->{user_id} || 0;
        unless ($is_staff || ($ticket->user_id && $ticket->user_id == $user_id)) {
            $c->stash(error_msg => 'Permission denied.', template => 'CSC/HelpDesk/ticket_status.tt', tickets => []);
            $c->forward($c->view('TT'));
            return;
        }

        my $reply_now = Comserv::Util::AppTime->now_utc;

        if ($sender_type eq 'user' && ($ticket->status eq 'closed' || $ticket->status eq 'resolved')) {
            $ticket->update({ status => 'open', updated_at => $reply_now, closed_at => undef });
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_reply',
                "Ticket $ticket_number reopened by customer reply");
        } else {
            $ticket->update({ updated_at => $reply_now });
        }

        my $msg = $schema->resultset('TicketMessage')->create({
            ticket_id    => $ticket->id,
            sender_type  => $sender_type,
            sender_name  => $sender_name,
            sender_email => $sender_email,
            body         => $body_text,
            created_at   => $reply_now,
        });
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'ticket_reply',
            "Message inserted OK: id=" . $msg->id . " ticket_id=" . $ticket->id);

        my $public_ticket_url = do {
            my $public_domain = '';
            eval {
                my $site_rec = $schema->resultset('Site')->search(
                    { name => $ticket->site_name },
                    { rows => 1 }
                )->first;
                if ($site_rec) {
                    my $domain_rec = $schema->resultset('SiteDomain')->search(
                        { site_id => $site_rec->id },
                        { rows => 1 }
                    )->first;
                    $public_domain = $domain_rec->domain if $domain_rec;
                }
            };
            $public_domain
                ? 'https://' . $public_domain . '/HelpDesk/ticket/view/' . $ticket_number
                : $c->uri_for('/HelpDesk/ticket/view/' . $ticket_number)->as_string;
        };

        if ($sender_type eq 'staff') {
            my $to_email = $ticket->email || '';
            # Respect per-ticket email disable (for spam etc.)
            my $emails_disabled = 0;
            if ($ticket->metadata) {
                my $meta = eval { JSON->new->decode($ticket->metadata) } || {};
                $emails_disabled = $meta->{emails_disabled} ? 1 : 0;
            }
            if ($to_email && !$emails_disabled) {
                my $subject = "Re: [Ticket " . $ticket->ticket_number . "] " . $ticket->subject;
                my $body    = "Hello,\n\n"
                    . "A staff member has replied to your support ticket.\n\n"
                    . "--- Reply from $sender_name ---\n$body_text\n\n"
                    . "View your ticket: $public_ticket_url\n\n"
                    . "Regards,\n$site_name Support Team";
                eval { $c->model('Mail')->send_email($c, $to_email, $subject, $body) };
                $self->logging->log_with_details($c, $@ ? 'error' : 'info', __FILE__, __LINE__, 'ticket_reply',
                    $@ ? "Email to submitter failed: $@" : "Reply email sent to $to_email");
            } else {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'ticket_reply',
                    "No email address on ticket " . $ticket->ticket_number . " — skipping notification email");
            }
        } elsif ($sender_type eq 'user') {
            my $site_id   = $c->session->{site_id} || undef;
            my $from_email = '';
            eval {
                if ($c->model('Mail')->can('get_smtp_config')) {
                    my $smtp_cfg = $c->model('Mail')->get_smtp_config($c, $site_id);
                    $from_email  = $smtp_cfg->{from} || $smtp_cfg->{username} || '';
                }
            };
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_reply',
                "Customer reply on ticket " . $ticket->ticket_number . "; staff notify email: " . ($from_email || 'none'));
            if ($from_email) {
                my $staff_subject = "[HelpDesk] Customer reply on Ticket " . $ticket->ticket_number;
                my $staff_body    = "A customer has replied to ticket " . $ticket->ticket_number . ".\n\n"
                    . "Subject: " . $ticket->subject . "\n"
                    . "From: $sender_name ($sender_email)\n\n"
                    . "--- Reply ---\n$body_text\n\n"
                    . "View ticket: " . $c->uri_for('/HelpDesk/admin/tickets/open') . "\n\n"
                    . "Regards,\n$site_name HelpDesk";
                eval { $c->model('Mail')->send_email($c, $from_email, $staff_subject, $staff_body) };
                $self->logging->log_with_details($c, $@ ? 'error' : 'info', __FILE__, __LINE__, 'ticket_reply',
                    $@ ? "Staff notify email failed: $@" : "Staff notify email sent to $from_email");
            }
        }

        $self->_notify_site_admins($c,
            ticket  => $ticket,
            subject => "[HelpDesk] Reply on ticket " . $ticket->ticket_number . ": " . $ticket->subject,
            body    => "A " . ($sender_type eq 'staff' ? 'staff' : 'customer') . " reply has been posted on ticket "
                     . $ticket->ticket_number . " (" . $site_name . ").\n\n"
                     . "From: $sender_name" . ($sender_email ? " <$sender_email>" : '') . "\n\n"
                     . "--- Reply ---\n$body_text\n\n"
                     . "View ticket: " . $c->uri_for('/HelpDesk/admin/tickets/open'),
            event   => 'ticket_reply',
        );

        $self->_fire_ticket_webhook($c,
            event  => 'ticket.replied',
            change => 'reply',
            ticket => $ticket,
        );

        $c->flash->{success_msg} = 'Your reply has been posted.';

    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'ticket_reply',
            "Error posting reply: $_");
        $c->flash->{error_msg} = 'Error posting reply: ' . $_;
    };

    $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
}

=head2 ticket_update_status

Staff-only action to change a ticket's status and optionally leave an audit note.
POST /HelpDesk/ticket/update_status/<ticket_number>
  params: new_status, resolution (optional note)

=cut

sub ticket_update_status :Chained('ticket_base') :PathPart('update_status') :Args(1) {
    my ($self, $c, $ticket_number) = @_;

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    unless ($self->_is_staff($c)) {
        $c->flash->{error_msg} = 'Permission denied.';
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $new_status  = $c->req->params->{new_status}  || '';
    my $note        = $c->req->params->{resolution}   || '';
    my $valid_statuses = { open => 1, in_progress => 1, awaiting_response => 1, resolved => 1, closed => 1 };

    unless ($valid_statuses->{$new_status}) {
        $c->flash->{error_msg} = "Invalid status: $new_status";
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $staff_name  = ($c->session->{first_name} || $c->session->{firstname} || '') . ' ' . ($c->session->{last_name} || $c->session->{lastname} || '');
    $staff_name     = $c->session->{username} || 'Staff' unless $staff_name =~ /\S/;
    my $now = Comserv::Util::AppTime->now_utc;
    my $site_name   = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number });

        unless ($ticket) {
            $c->flash->{error_msg} = 'Ticket not found.';
            $c->res->redirect($c->uri_for('/HelpDesk/admin/tickets/open'));
            return;
        }

        my $old_status = $ticket->status;
        my %update = (
            status     => $new_status,
            updated_at => $now,
        );
        $update{closed_at}  = $now  if $new_status eq 'closed' || $new_status eq 'resolved';
        $update{resolution} = $note if $note;
        $ticket->update(\%update);

        my $status_label = {
            open              => 'Open',
            in_progress       => 'In Progress',
            awaiting_response => 'Awaiting Customer Response',
            resolved          => 'Resolved',
            closed            => 'Closed',
        }->{$new_status} || $new_status;

        my $audit_body = "Status changed from \u$old_status to: $status_label";
        $audit_body   .= "\n\nNote: $note" if $note;

        $schema->resultset('TicketMessage')->create({
            ticket_id    => $ticket->id,
            sender_type  => "system",  # internal todo note, not a customer reply
            sender_name  => $staff_name,
            sender_email => $c->session->{email} || '',
            body         => $audit_body,
            created_at   => $now,
        });

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_update_status',
            "Ticket $ticket_number status changed: $old_status -> $new_status by $staff_name");

        my $public_ticket_url = do {
            my $public_domain = '';
            eval {
                my $site_rec = $schema->resultset('Site')->search(
                    { name => $ticket->site_name }, { rows => 1 }
                )->first;
                if ($site_rec) {
                    my $domain_rec = $schema->resultset('SiteDomain')->search(
                        { site_id => $site_rec->id }, { rows => 1 }
                    )->first;
                    $public_domain = $domain_rec->domain if $domain_rec;
                }
            };
            $public_domain
                ? 'https://' . $public_domain . '/HelpDesk/ticket/view/' . $ticket_number
                : $c->uri_for('/HelpDesk/ticket/view/' . $ticket_number)->as_string;
        };

        my $emails_disabled = 0;
        if ($ticket->metadata) {
            my $meta = eval { JSON->new->decode($ticket->metadata) } || {};
            $emails_disabled = $meta->{emails_disabled} ? 1 : 0;
        }
        if (($new_status eq 'closed' || $new_status eq 'resolved' || $new_status eq 'awaiting_response')
            && $ticket->email && !$emails_disabled) {
            my ($email_subject, $email_body);
            if ($new_status eq 'awaiting_response') {
                $email_subject = "[Ticket " . $ticket->ticket_number . "] We need your response";
                $email_body    = "Hello,\n\n"
                    . "Your support ticket (" . $ticket->ticket_number . ") is awaiting your response.\n\n"
                    . "Ticket: " . $ticket->subject . "\n\n"
                    . ($note ? "Staff note: $note\n\n" : '')
                    . "Please reply at: $public_ticket_url\n\n"
                    . "If we do not hear back within 14 days, the ticket will be closed automatically.\n\n"
                    . "Regards,\n$site_name Support Team";
            } elsif ($new_status eq 'resolved') {
                $email_subject = "[Ticket " . $ticket->ticket_number . "] Your ticket has been resolved";
                $email_body    = "Hello,\n\n"
                    . "Your support ticket (" . $ticket->ticket_number . ") has been marked as resolved.\n\n"
                    . "Ticket: " . $ticket->subject . "\n\n"
                    . ($note ? "Resolution: $note\n\n" : '')
                    . "If this did not resolve your issue, you can reply to reopen: $public_ticket_url\n\n"
                    . "Regards,\n$site_name Support Team";
            } elsif ($new_status eq 'closed') {
                $email_subject = "[Ticket " . $ticket->ticket_number . "] Your ticket has been closed";
                $email_body    = "Hello,\n\n"
                    . "Your support ticket (" . $ticket->ticket_number . ") has been closed.\n\n"
                    . "Ticket: " . $ticket->subject . "\n\n"
                    . ($note ? "Note: $note\n\n" : '')
                    . "If you need further assistance, you can reply to reopen the ticket: $public_ticket_url\n\n"
                    . "Regards,\n$site_name Support Team";
            }
            eval { $c->model('Mail')->send_email($c, $ticket->email, $email_subject, $email_body) };
            $self->logging->log_with_details($c, $@ ? 'error' : 'info', __FILE__, __LINE__, 'ticket_update_status',
                $@ ? "Status-change email failed: $@" : "Status-change email sent to " . $ticket->email);
        }

        $self->_fire_ticket_webhook($c,
            event  => 'ticket.updated',
            change => 'status',
            ticket => $ticket,
        );

        $c->flash->{success_msg} = "Ticket status updated to: $status_label";

    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'ticket_update_status',
            "Error updating status for $ticket_number: $_");
        $c->flash->{error_msg} = 'Error updating ticket status: ' . $_;
    };

    $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
}

=head2 assign_ticket

Staff-only: assign (or unassign) a ticket to a user/staff member.
POST /HelpDesk/ticket/assign/<ticket_number>
  params: assignee (username, name, or empty to unassign)

Also records a system audit message on the ticket.

=cut

sub assign_ticket :Chained('ticket_base') :PathPart('assign') :Args(1) {
    my ($self, $c, $ticket_number) = @_;

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    unless ($self->_is_staff($c)) {
        $c->flash->{error_msg} = 'Permission denied.';
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $assignee = $c->req->params->{assignee} || '';
    $assignee =~ s/^\s+|\s+$//g;  # trim

    my $staff_name = ($c->session->{first_name} || $c->session->{firstname} || '') . ' ' . ($c->session->{last_name} || $c->session->{lastname} || '');
    $staff_name    = $c->session->{username} || 'Staff' unless $staff_name =~ /\S/;
    my $now = Comserv::Util::AppTime->now_utc;
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number });

        unless ($ticket) {
            $c->flash->{error_msg} = 'Ticket not found.';
            $c->res->redirect($c->uri_for('/HelpDesk/admin/tickets/open'));
            return;
        }

        my $old = $ticket->assigned_to || '';
        my %update = ( updated_at => $now );
        if ($assignee) {
            $update{assigned_to} = $assignee;
        } else {
            $update{assigned_to} = undef;
        }

        $ticket->update(\%update);

        my $audit_body;
        if ($assignee) {
            if ($old && $old ne $assignee) {
                $audit_body = "Reassigned from '$old' to '$assignee' by $staff_name";
            } else {
                $audit_body = "Assigned to '$assignee' by $staff_name";
            }
        } else {
            $audit_body = "Unassigned (was '$old') by $staff_name" if $old;
            $audit_body ||= "Unassigned by $staff_name";
        }

        $schema->resultset('TicketMessage')->create({
            ticket_id    => $ticket->id,
            sender_type  => 'system',
            sender_name  => $staff_name,
            sender_email => $c->session->{email} || '',
            body         => $audit_body,
            created_at   => $now,
        });

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'assign_ticket',
            "Ticket $ticket_number assigned_to=" . ($assignee || 'NULL') . " by $staff_name");

        $self->_fire_ticket_webhook($c,
            event  => 'ticket.updated',
            change => 'assign',
            ticket => $ticket,
        );

        $c->flash->{success_msg} = $assignee
            ? "Ticket assigned to: $assignee"
            : "Ticket unassigned";
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'assign_ticket',
            "Error assigning $ticket_number: $_");
        $c->flash->{error_msg} = 'Error assigning ticket: ' . $_;
    };

    $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
}


=head2 update_priority

Staff-only: change ticket priority.
POST /HelpDesk/ticket/update_priority/<ticket_number>
  params: new_priority (low|medium|high|critical)

=cut

sub update_priority :Chained('ticket_base') :PathPart('update_priority') :Args(1) {
    my ($self, $c, $ticket_number) = @_;
    return unless $self->_require_admin($c);

    unless (uc($c->req->method // '') eq 'POST') {
        $c->flash->{error_msg} = 'Invalid request method.';
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $new_priority = lc($c->req->params->{new_priority} || '');
    $new_priority =~ s/[^a-z]//g;
    my %ok = map { $_ => 1 } qw(low medium high critical);
    unless ($ok{$new_priority}) {
        $c->flash->{error_msg} = "Invalid priority: $new_priority";
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $staff_name = $c->session->{username} || $c->session->{user_name} || 'staff';
    my $site_name  = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number });
        unless ($ticket) {
            $c->flash->{error_msg} = 'Ticket not found.';
            $c->res->redirect($c->uri_for('/HelpDesk/admin/tickets/open'));
            return;
        }

        my $old = $ticket->priority || 'medium';
        my $now = Comserv::Util::AppTime->now_utc;
        $ticket->update({ priority => $new_priority, updated_at => $now });

        $schema->resultset('TicketMessage')->create({
            ticket_id    => $ticket->id,
            sender_type  => 'system',
            sender_name  => $staff_name,
            sender_email => $c->session->{email} || '',
            body         => "Priority changed from $old to $new_priority by $staff_name",
            created_at   => $now,
        });

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_priority',
            "Ticket $ticket_number priority $old -> $new_priority by $staff_name");

        $self->_fire_ticket_webhook($c,
            event  => 'ticket.updated',
            change => 'priority',
            ticket => $ticket,
        );

        $c->flash->{success_msg} = "Ticket priority updated to: $new_priority";
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_priority',
            "Error updating priority for $ticket_number: $_");
        $c->flash->{error_msg} = 'Error updating priority: ' . $_;
    };

    $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
}

=head2 send_reminder

Staff-only: send a reminder email to the ticket submitter asking them to check their ticket.

=cut

sub send_reminder :Chained('ticket_base') :PathPart('remind') :Args(1) {
    my ($self, $c, $ticket_number) = @_;

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    unless ($self->_is_staff($c)) {
        $c->flash->{error_msg} = 'Permission denied.';
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $now = Comserv::Util::AppTime->now_utc;
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';
    my $staff_name = ($c->session->{first_name} || $c->session->{firstname} || '') . ' ' . ($c->session->{last_name} || $c->session->{lastname} || '');
    $staff_name    = $c->session->{username} || 'Staff' unless $staff_name =~ /\S/;

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number });

        unless ($ticket) {
            $c->flash->{error_msg} = 'Ticket not found.';
            $c->res->redirect($c->uri_for('/HelpDesk/admin/tickets/open'));
            return;
        }

        unless ($ticket->email) {
            $c->flash->{error_msg} = 'No email address on this ticket — cannot send reminder.';
            $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
            return;
        }

        # Check if emails are disabled for this ticket
        my $emails_disabled = 0;
        if ($ticket->metadata) {
            my $meta = eval { JSON->new->decode($ticket->metadata) } || {};
            $emails_disabled = $meta->{emails_disabled} ? 1 : 0;
        }
        if ($emails_disabled) {
            $c->flash->{error_msg} = 'Email notifications are disabled for this ticket.';
            $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
            return;
        }

        my $public_ticket_url = do {
            my $public_domain = '';
            eval {
                my $site_rec = $schema->resultset('Site')->search(
                    { name => $ticket->site_name }, { rows => 1 }
                )->first;
                if ($site_rec) {
                    my $domain_rec = $schema->resultset('SiteDomain')->search(
                        { site_id => $site_rec->id }, { rows => 1 }
                    )->first;
                    $public_domain = $domain_rec->domain if $domain_rec;
                }
            };
            $public_domain
                ? 'https://' . $public_domain . '/HelpDesk/ticket/view/' . $ticket_number
                : $c->uri_for('/HelpDesk/ticket/view/' . $ticket_number)->as_string;
        };

        my $email_subject = "[Ticket " . $ticket->ticket_number . "] Reminder: your ticket needs attention";
        my $email_body    = "Hello,\n\n"
            . "This is a friendly reminder that your support ticket is awaiting your response.\n\n"
            . "Ticket:  " . $ticket->ticket_number . "\n"
            . "Subject: " . $ticket->subject . "\n\n"
            . "Please visit the link below to view and reply:\n$public_ticket_url\n\n"
            . "If this matter has been resolved, no action is needed.\n"
            . "Tickets with no response within 14 days are closed automatically.\n\n"
            . "Regards,\n$site_name Support Team";

        eval { $c->model('Mail')->send_email($c, $ticket->email, $email_subject, $email_body) };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_reminder',
                "Reminder email failed for $ticket_number: $@");
            $c->flash->{error_msg} = 'Failed to send reminder email.';
        } else {
            $schema->resultset('TicketMessage')->create({
                ticket_id    => $ticket->id,
                sender_type  => "system",  # internal todo note, not a customer reply
                sender_name  => $staff_name,
                sender_email => $c->session->{email} || '',
                body         => "Reminder email sent to " . $ticket->email,
                created_at   => $now,
            });
            $ticket->update({ updated_at => $now });
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_reminder',
                "Reminder email sent for $ticket_number to " . $ticket->email);
            $c->flash->{success_msg} = 'Reminder email sent to ' . $ticket->email;
        }

    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_reminder',
            "Error in send_reminder for $ticket_number: $_");
        $c->flash->{error_msg} = 'Error sending reminder: ' . $_;
    };

    $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
}
=head2 create_todo

Create a todo to work on the HelpDesk ticket
POST /HelpDesk/ticket/create_todo/<ticket_number>
  params: todo_type (work_on | escalate), note (optional)

=cut

sub create_todo :Chained('ticket_base') :PathPart('create_todo') :Args(1) {
    my ($self, $c, $ticket_number) = @_;

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    unless ($self->_is_staff($c)) {
        $c->flash->{error_msg} = 'Permission denied.';
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $todo_type = $c->req->params->{todo_type} || 'work_on';
    my $note      = $c->req->params->{note} || '';
    my $valid_types = { work_on => 1, escalate => 1 };

    unless ($valid_types->{$todo_type}) {
        $c->flash->{error_msg} = "Invalid todo type: $todo_type";
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $now = Comserv::Util::AppTime->now_utc;
    my $staff_name = ($c->session->{first_name} || $c->session->{firstname} || '') . ' ' . ($c->session->{last_name} || $c->session->{lastname} || '');
    $staff_name  = $c->session->{username} || 'Staff' unless $staff_name =~ /\S/;
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';
    my $current_date = Comserv::Util::AppTime->today_ymd_for($c);
    my $username     = $c->session->{username} || 'admin';
    my $user_id      = $c->session->{user_id} || 1;

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number });

        unless ($ticket) {
            $c->flash->{error_msg} = 'Ticket not found.';
            $c->res->redirect($c->uri_for('/HelpDesk/admin/tickets/open'));
            return;
        }

        # Resolve project_code / project_id safely. SupportTicket has no project_code column.
        # Prefer a project matching the ticket's site_name, else fall back to PLANNING.
        my $project_code = 'PLANNING';
        my $project_id   = 1;
        eval {
            my $site = $ticket->site_name || $site_name || 'default';
            my $proj = $schema->resultset('Project')->search(
                { sitename => $site },
                { rows => 1, order_by => 'id' }
            )->first;
            if ($proj) {
                $project_code = $proj->project_code || 'PLANNING';
                $project_id   = $proj->id;
            } else {
                $proj = $schema->resultset('Project')->search(
                    { project_code => 'PLANNING' },
                    { rows => 1 }
                )->first;
                if ($proj) {
                    $project_code = $proj->project_code;
                    $project_id   = $proj->id;
                }
            }
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create_todo',
                "Project lookup failed for $ticket_number, using PLANNING: $@");
        }

        # Auto-assign ticket to current staff when using "Work On" (claim it)
        if ($todo_type eq 'work_on') {
            my $current = $ticket->assigned_to || '';
            if (!$current || $current ne $username) {
                $ticket->update({ assigned_to => $username, updated_at => $now });
                $schema->resultset('TicketMessage')->create({
                    ticket_id    => $ticket->id,
                    sender_type  => 'system',
                    sender_name  => $staff_name,
                    sender_email => $c->session->{email} || '',
                    body         => "Ticket assigned to $username (Work On)",
                    created_at   => $now,
                });
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_todo',
                    "Auto-assigned ticket $ticket_number to $username via Work On");
            }
        }

        my $todo = $schema->resultset('Todo')->create({
            sitename            => $site_name,
            start_date          => $current_date,
            due_date            => $current_date,
            parent_todo         => '',
            subject             => "HelpDesk Ticket: " . $ticket->ticket_number,
            description         => "Working on ticket [" . $ticket->ticket_number . "]:\n" . ($note ? $note : 'No note provided'),
            estimated_man_hours => 1,
            status              => 'open',
            todo_type           => $todo_type,
            priority            => 3,
            project_code        => $project_code,
            project_id          => $project_id,
            username_of_poster  => $username,
            last_mod_by         => $username,
            last_mod_date       => $current_date,
            date_time_posted    => $current_date . ' 00:00:00',
            user_id             => $user_id,
            group_of_poster     => 'admin',
            share               => 0,
            developer           => $username,
            accumulative_time   => '00:00:00',
            is_blocking         => 0,
        });

        # Add a ticket message about the todo creation
        # IMPORTANT: This is internal tracking only. We deliberately do NOT email the guest.
        # Use explicit reply or status for customer notification. Use Disable emails button for spam.
        $schema->resultset('TicketMessage')->create({
            ticket_id    => $ticket->id,
            sender_type  => "system",  # internal todo note, not a customer reply
            sender_name  => $staff_name,
            sender_email => $c->session->{email} || '',
            body         => "Todo created: $todo_type to work on ticket $ticket_number. Todo ID: " . ($todo->record_id || $todo->id) . ". (internal, no email sent to guest)",
            created_at   => $now,
        });

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_todo',
            "Created $todo_type todo for ticket $ticket_number by $staff_name");

        my $todo_id = $todo->record_id || $todo->id;
        $c->flash->{success_msg} = 'A todo has been created for this ticket.';
        $c->flash->{created_todo_id} = $todo_id;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_todo',
            "Error creating todo for $ticket_number: $_");
        $c->flash->{error_msg} = 'Error creating todo: ' . $_;
    };

    $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
}

=head2 escalate_ticket

Escalate a HelpDesk ticket with a follow-up todo
POST /HelpDesk/ticket/escalate_ticket/<ticket_number>
  params: note (optional)

=cut

sub escalate_ticket :Chained('ticket_base') :PathPart('escalate_ticket') :Args(1) {
    my ($self, $c, $ticket_number) = @_;

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    unless ($self->_is_staff($c)) {
        $c->flash->{error_msg} = 'Permission denied.';
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $note = $c->req->params->{note} || '';
    my $now = Comserv::Util::AppTime->now_utc;
    my $staff_name = ($c->session->{first_name} || $c->session->{firstname} || '') . ' ' . ($c->session->{last_name} || $c->session->{lastname} || '');
    $staff_name  = $c->session->{username} || 'Staff' unless $staff_name =~ /\S/;
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';
    my $current_date = Comserv::Util::AppTime->today_ymd_for($c);
    my $username     = $c->session->{username} || 'admin';
    my $user_id      = $c->session->{user_id} || 1;

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number });

        unless ($ticket) {
            $c->flash->{error_msg} = 'Ticket not found.';
            $c->res->redirect($c->uri_for('/HelpDesk/admin/tickets/open'));
            return;
        }

        my $todo = $schema->resultset('Todo')->create({
            sitename            => $site_name,
            start_date          => $current_date,
            due_date            => $current_date,
            parent_todo         => '',
            subject             => "Escalate HelpDesk Ticket: " . $ticket->ticket_number,
            description         => "Escalating ticket [" . $ticket->ticket_number . "]:\n" . ($note ? $note : ''),
            estimated_man_hours => 2,
            status              => 'open',
            todo_type           => 'escalate',
            priority            => 5,  # High priority for escalation
            project_code        => 'PLANNING',
            project_id          => 1,
            username_of_poster  => $username,
            last_mod_by         => $username,
            last_mod_date       => $current_date,
            date_time_posted    => $current_date . ' 00:00:00',
            user_id             => $user_id,
            group_of_poster     => 'admin',
            share               => 0,
            developer           => $username,
            accumulative_time   => '00:00:00',
            is_blocking         => 0,
        });

        # Add a ticket message about the escalation
        $schema->resultset('TicketMessage')->create({
            ticket_id    => $ticket->id,
            sender_type  => "system",  # internal todo note, not a customer reply
            sender_name  => $staff_name,
            sender_email => $c->session->{email} || '',
            body         => "Ticket escalated. Todo created: escalate (Todo ID: " . ($todo->record_id || $todo->id) . "). Note: $note",
            created_at   => $now,
        });

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'escalate_ticket',
            "Escalated ticket $ticket_number with todo by $staff_name");

        my $todo_id = $todo->record_id || $todo->id;
        $c->flash->{success_msg} = 'A todo has been created for this ticket.';
        $c->flash->{created_todo_id} = $todo_id;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'escalate_ticket',
            "Error escalating ticket $ticket_number: $_");
        $c->flash->{error_msg} = 'Error escalating ticket: ' . $_;
    };

    $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
}

=head2 toggle_customer_emails

Staff-only: enable or disable all email notifications to the ticket submitter.
Useful for spam tickets so no emails are sent at all.
POST /HelpDesk/ticket/toggle_customer_emails/<ticket_number>
  params: disable=1 or disable=0

=cut

sub toggle_customer_emails :Chained('ticket_base') :PathPart('toggle_customer_emails') :Args(1) {
    my ($self, $c, $ticket_number) = @_;

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    unless ($self->_is_staff($c)) {
        $c->flash->{error_msg} = 'Permission denied.';
        $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
        return;
    }

    my $disable = $c->req->params->{disable} ? 1 : 0;

    try {
        my $schema = $c->model('DBEncy')->schema;
        my $ticket = $schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number });

        unless ($ticket) {
            $c->flash->{error_msg} = 'Ticket not found.';
            $c->res->redirect($c->uri_for('/HelpDesk/admin/tickets/open'));
            return;
        }

        my $meta = {};
        if ($ticket->metadata) {
            $meta = eval { JSON->new->decode($ticket->metadata) } || {};
        }
        $meta->{emails_disabled} = $disable;

        $ticket->update({ metadata => JSON->new->utf8->encode($meta) });

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'toggle_customer_emails',
            ($disable ? 'Disabled' : 'Enabled') . " customer emails for ticket $ticket_number");

        $c->flash->{success_msg} = $disable
            ? 'Customer email notifications disabled for this ticket (no more emails will be sent).'
            : 'Customer email notifications enabled for this ticket.';
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'toggle_customer_emails', "Error: $_");
        $c->flash->{error_msg} = 'Error updating email setting.';
    };

    $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $ticket_number));
}

=head2 ticket_list

Show the authenticated user's tickets (or all tickets for admin)

=cut

sub queue :Chained('base') :PathPart('queue') :Args(0) {
    my ($self, $c) = @_;
    unless ($self->_is_staff($c)) {
        $c->res->redirect($c->uri_for('/HelpDesk'));
        return;
    }
    $self->_load_admin_tickets($c, 'open', 'Open Tickets Queue');
}

sub staff :Chained('base') :PathPart('staff') :Args(0) {
    my ($self, $c) = @_;
    unless ($self->_is_staff($c)) {
        $c->res->redirect($c->uri_for('/HelpDesk'));
        return;
    }
    $self->_load_admin_tickets($c, undef, 'All Staff Tickets');
}

sub ticket_list :Chained('ticket_base') :PathPart('list') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ticket_list',
        "Loading ticket list");

    my $user_id   = $c->session->{user_id} || 0;
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';
    my $is_admin  = $self->_is_staff($c);

    try {
        my $schema = $c->model('DBEncy')->schema;
        my %search = $is_admin
            ? ( site_name => $site_name )
            : ( user_id   => $user_id, site_name => $site_name );

        my @tickets = $schema->resultset('SupportTicket')->search(
            \%search,
            { order_by => { -desc => 'created_at' }, rows => 50 }
        )->all;

        my $title = $is_admin ? 'All Site Tickets (Staff)' : 'My Support Tickets';
        $c->stash(
            template      => 'CSC/HelpDesk/ticket_status.tt',
            tickets       => \@tickets,
            title         => $title,
            is_staff      => $is_admin,
            is_admin_view => $is_admin ? 1 : 0,
        );
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'ticket_list',
            "Error loading tickets: $_");
        $c->stash(
            template  => 'CSC/HelpDesk/ticket_status.tt',
            tickets   => [],
            error_msg => 'Error loading tickets.',
        );
    };

    $c->forward($c->view('TT'));
}

=head2 default

Fallback for HelpDesk URLs that don't match any actions

=cut

sub api_search_tickets :Chained('base') :PathPart('api/search_tickets') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json');
    $c->response->headers->header('Cache-Control' => 'no-store');

    my $q         = $c->req->param('q') || '';
    my $limit     = int($c->req->param('limit') || 20);
    $limit        = 50 if $limit > 50;
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';
    my $is_csc    = (lc($site_name) eq 'csc');
    my $is_staff  = $self->_is_staff($c);

    unless ($q) {
        $c->response->body(JSON->new->encode({ error => 'q parameter required', tickets => [] }));
        return;
    }

    my @results;
    eval {
        my $schema = $c->model('DBEncy')->schema;
        my $like   = { -like => '%' . $q . '%' };
        my %where  = (
            -or => [
                subject     => $like,
                description => $like,
                category    => $like,
                ticket_number => $like,
            ]
        );
        $where{site_name} = $site_name unless $is_csc || $is_staff;

        my @tickets = $schema->resultset('SupportTicket')->search(
            \%where,
            { order_by => { -desc => 'created_at' }, rows => $limit }
        )->all;

        for my $t (@tickets) {
            push @results, {
                ticket_number => $t->ticket_number,
                site_name     => $t->site_name,
                subject       => $t->subject,
                category      => $t->category || 'other',
                priority      => $t->priority  || 'medium',
                status        => $t->status,
                created_at    => $t->created_at . '',
                summary       => do {
                    my $d = $t->description || '';
                    length($d) > 200 ? substr($d, 0, 200) . '…' : $d;
                },
            };
        }
    };

    $c->response->body(JSON->new->encode({
        query   => $q,
        count   => scalar(@results),
        tickets => \@results,
    }));
}

sub tickets_alert :Chained('base') :PathPart('admin/tickets_alert') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    if (($ENV{COMSERV_NO_HEALTH_LOG} // '') eq '1') {
        $c->response->body('{"open_count":0,"skipped":1}');
        return;
    }
    $c->response->content_type('application/json');
    unless ($self->_is_staff($c)) {
        $c->response->body('{"open_count":0}');
        return;
    }
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName} || 'default';
    my $is_csc    = (lc($site_name) eq 'csc');
    my $count = 0;
    eval {
        my $schema = $c->model('DBEncy')->schema;
        my %search = (status => 'open');
        $search{site_name} = $site_name unless $is_csc;
        $count = $schema->resultset('SupportTicket')->search(\%search)->count;
    };
    $c->response->headers->header('Cache-Control' => 'no-store');
    $c->response->body('{"open_count":' . ($count + 0) . '}');
}

=head2 _notify_site_admins

Send an email + application alert to all active admin/helpdesk users for the
ticket's site whenever a new ticket is submitted or a reply is posted.

=cut

sub _auto_close_stale_tickets {
    my ($self, $c) = @_;

    my $auto_close_days = 14;
    my $now = Comserv::Util::AppTime->now_utc;
    my $cutoff_epoch    = time() - ($auto_close_days * 86400);
    my $cutoff_dt = Comserv::Util::AppTime->from_epoch_utc($cutoff_epoch);

    eval {
        my $schema = $c->model('DBEncy')->schema;

        my @stale = $schema->resultset('SupportTicket')->search(
            {
                status     => 'awaiting_response',
                updated_at => { '<', $cutoff_dt },
            },
            { rows => 50 }
        )->all;

        for my $ticket (@stale) {
            $ticket->update({
                status     => 'closed',
                closed_at  => $now,
                updated_at => $now,
            });

            $schema->resultset('TicketMessage')->create({
                ticket_id    => $ticket->id,
                sender_type  => "system",  # internal todo note, not a customer reply
                sender_name  => 'System',
                sender_email => '',
                body         => "Ticket automatically closed after $auto_close_days days with no customer response.",
                created_at   => $now,
            });

            if ($ticket->email) {
                my $site_name = $ticket->site_name || 'Support';
                eval {
                    $c->model('Mail')->send_email($c, $ticket->email,
                        "[Ticket " . $ticket->ticket_number . "] Ticket closed — no response received",
                        "Hello,\n\n"
                        . "Your support ticket (" . $ticket->ticket_number . ") has been automatically closed "
                        . "because no response was received within $auto_close_days days.\n\n"
                        . "Ticket: " . $ticket->subject . "\n\n"
                        . "If you still need assistance, please submit a new support ticket.\n\n"
                        . "Regards,\n$site_name Support Team"
                    );
                };
            }

            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_auto_close_stale_tickets',
                "Auto-closed stale ticket " . $ticket->ticket_number . " (awaiting_response > $auto_close_days days)");
        }

        return scalar @stale;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_auto_close_stale_tickets',
            "Error during auto-close: $@");
    }
}

# --- Public-form anti-spam helpers (ticket submit + contact) ---

# Operands are always 2..9 so sum is always 4..18 (never 0).
# Store operands in session so a stale/partial render can still show a real question
# and validation can refuse a form that never issued a challenge.
sub _issue_math_challenge {
    my ($self, $c) = @_;
    my $num1 = int(rand(8)) + 2;
    my $num2 = int(rand(8)) + 2;
    my $sum  = $num1 + $num2;
    $c->session->{math_challenge_a}   = $num1;
    $c->session->{math_challenge_b}   = $num2;
    $c->session->{math_challenge_sum} = $sum;
    $c->session->{math_challenge_issued_at} = time();
    $self->_hs_issue_form_guards($c);
    return ($num1, $num2);
}

# True when this session has no authenticated user (public form submitters).
sub _is_public_guest {
    my ($self, $c) = @_;
    my $uid = $c->session->{user_id};
    return 1 unless defined $uid && "$uid" =~ /^\d+$/ && $uid > 0;
    my $uname = $c->session->{username} // '';
    return 1 if $uname eq '' || lc($uname) eq 'guest';
    return 0;
}

# Guests may not set critical/high — bots always pick Critical. Staff keep full scale.
sub _normalize_public_priority {
    my ($self, $c, $priority) = @_;
    $priority = lc($priority // 'medium');
    $priority =~ s/[^a-z]//g;
    my %ok = map { $_ => 1 } qw(low medium high critical);
    $priority = 'medium' unless $ok{$priority};
    if ($self->_is_public_guest($c)) {
        # Cap guests at medium so spam cannot force critical alerts
        return 'medium' if $priority eq 'high' || $priority eq 'critical';
    }
    return $priority;
}

sub _normalize_public_category {
    my ($self, $c, $category) = @_;
    $category = lc($category // 'other');
    $category =~ s/[^a-z_]//g;
    my %ok = map { $_ => 1 } qw(technical billing account feature other);
    return $ok{$category} ? $category : 'other';
}

sub _record_public_submit {
    my ($self, $c) = @_;
    my $now = time();
    my $key = 'hd_public_submits';
    my $list = $c->session->{$key} || [];
    $list = [] unless ref $list eq 'ARRAY';
    push @$list, $now;
    # keep last hour only
    @$list = grep { defined $_ && ($_ > $now - 3600) } @$list;
    $c->session->{$key} = $list;
    $self->_record_public_ip_submit($c);
}

sub _sanitize_public_ip {
    my ($self, $ip) = @_;
    $ip = defined $ip ? "$ip" : 'unknown';
    $ip =~ s/[^0-9a-fA-F.:]/_/g;
    $ip = 'unknown' if $ip eq '';
    return $ip;
}

sub _public_ip_rate_dir {
    return '/tmp/comserv_hd_public_rate';
}

sub _public_ip_rate_file {
    my ($self, $c) = @_;
    my $dir = $self->_public_ip_rate_dir();
    unless (-d $dir) {
        mkdir $dir, 0700 or return;
    }
    my $ip = $self->_sanitize_public_ip($c->req->address || 'unknown');
    return "$dir/$ip";
}

sub _record_public_ip_submit {
    my ($self, $c) = @_;
    my $file = $self->_public_ip_rate_file($c) or return;
    my $fh;
    open $fh, '>>', $file or return;
    print {$fh} time() . "\n";
    close $fh;
}

sub _public_ip_rate_exceeded {
    my ($self, $c) = @_;
    my $file = $self->_public_ip_rate_file($c) or return 0;
    return 0 unless -f $file;
    my $now = time();
    my $count = 0;
    my $fh;
    open $fh, '<', $file or return 0;
    while (my $line = <$fh>) {
        $line =~ s/^\s+|\s+$//g;
        next unless $line =~ /^\d+$/;
        $count++ if ($line + 0) > ($now - 3600);
    }
    close $fh;
    # guests: max 5 public HelpDesk submits per IP / rolling hour
    return $count >= 5 ? 1 : 0;
}

sub _public_submit_rate_exceeded {
    my ($self, $c) = @_;
    my $now  = time();
    my $list = $c->session->{hd_public_submits} || [];
    if (ref $list eq 'ARRAY') {
        my @recent = grep { defined $_ && ($_ > $now - 3600) } @$list;
        # guests: max 3 public HelpDesk submits per session/hour
        return 1 if scalar(@recent) >= 3;
    }
    return $self->_public_ip_rate_exceeded($c) ? 1 : 0;
}

sub _looks_like_spam_content {
    my ($self, $subject, $body) = @_;
    require Comserv::Util::SpamGuard;
    return Comserv::Util::SpamGuard->looks_like_spam($subject, $body);
}

# Returns error message string on failure, empty string if OK.
# Fail-closed on missing/invalid math session. Math required for public guests.
# Content filter always runs (even for logged-in users on public forms).
# Order: honeypot → rate (session+IP) → content → guest math (CSC-20260911-6270)
sub _spam_guard_fail {
    my ($self, $c, $event, $subject, $body, %opt) = @_;
    my $ip = $self->_client_ip($c) || 'unknown';
    $event ||= 'spam_guard';

    my $honeypot = $c->req->params->{website} // '';
    if ($honeypot ne '') {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $event,
            "Bot detected (honeypot filled) from ip=$ip");
        return 'Submission failed. Please try again.';
    }

    if ($self->_public_submit_rate_exceeded($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $event,
            "Rate limit exceeded for HelpDesk public submit ip=$ip");
        return 'Too many submissions. Please wait before trying again.';
    }

    if ($self->_is_public_guest($c) && $self->_hs_ip_rate_exceeded($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $event,
            "Per-IP rate limit exceeded ip=$ip");
        return 'Too many submissions from your network. Please wait an hour before trying again.';
    }

    # Content check before the guest math (main CSC-20260911-6270); skipped when
    # quarantine scoring is on (helpdesk), so the ticket is held instead of rejected.
    if (!$opt{skip_content} && $self->_looks_like_spam_content($subject, $body)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $event,
            "Spam content rejected from ip=$ip subject=" . substr($subject // '', 0, 80));
        return 'Your message was blocked by our spam filter. If this is a real support request, email support or rephrase without promotional links.';
    }

    if ($self->_hs_cfg($c, 'fill_token_enabled')) {
        my ($st, $age) = $self->_hs_check_token($self->_hs_secret($c),
            $c->req->params->{hd_ft}, ($c->sessionid // ''), time,
            $self->_hs_cfg($c, 'min_fill_seconds'), $self->_hs_cfg($c, 'max_fill_seconds'));
        if ($st ne 'ok') {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $event,
                "Fill-time token rejected ($st " . ($age // '') . ") ip=$ip");
            $c->stash->{hd_error_field} = 'form';
            return $st eq 'fast'
                ? 'That was quicker than we expected. Please take a moment to check your details, then submit again.'
                : 'Your form session expired. Please review your details and submit again.';
        }
        $c->stash->{hd_fill_seconds} = $age;
    }

    my $is_guest = $self->_is_public_guest($c);
    my $turnstile_ok = 0;
    if ($is_guest && $self->_hs_turnstile_active($c)) {
        my $tv = $self->_hs_turnstile_verify($c);
        if ($tv eq 'ok') {
            $turnstile_ok = 1;
        } elsif ($tv eq 'error') {
            $c->session->{hd_turnstile_down} = time;
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $event,
                "Turnstile verify unavailable; falling back to math captcha ip=$ip");
            return 'Our security check service is unavailable right now. Please answer the arithmetic question below and submit again.';
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $event, "Turnstile failed ip=$ip");
            $c->stash->{hd_error_field} = 'turnstile';
            return 'Security check failed. Please complete the verification and submit again.';
        }
    }
    if ($is_guest && !$turnstile_ok) {
        my $ans = $c->req->params->{math_challenge_ans};
        $ans = '' unless defined $ans;
        $ans =~ s/^\s+|\s+$//g;
        # Strip leading zeros / force pure digits — refuse empty, non-numeric, or "0"
        # when a real challenge sum is always 4..18.
        my $expected = $c->session->{math_challenge_sum};
        my $issued_at = $c->session->{math_challenge_issued_at} // 0;
        my $a = $c->session->{math_challenge_a};
        my $b = $c->session->{math_challenge_b};

        my $clear_challenge = sub {
            delete $c->session->{math_challenge_sum};
            delete $c->session->{math_challenge_a};
            delete $c->session->{math_challenge_b};
            delete $c->session->{math_challenge_issued_at};
        };

        my $fail = sub {
            my ($why) = @_;
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $event,
                "Math challenge failed ($why; submitted='$ans', expected='"
                . (defined $expected ? $expected : '') . "') from ip=$ip");
            $clear_challenge->();
            $c->stash->{hd_error_field} = 'math_challenge_ans';
            return 'The answer to the security question was not correct. Please answer the new question below and submit again.';
        };

        # Fail closed: no challenge issued, expired (>2h), or inconsistent operands
        return $fail->('missing sum')
            if !defined $expected || $expected eq '' || $expected !~ /^\d+$/;
        return $fail->('sum out of range')
            if $expected < 4 || $expected > 18;
        return $fail->('missing operands')
            if !defined $a || !defined $b || $a !~ /^\d+$/ || $b !~ /^\d+$/
               || ($a + $b) != $expected + 0;
        return $fail->('challenge expired')
            if $issued_at && (time() - $issued_at) > 7200;
        return $fail->('empty answer') if $ans eq '';
        return $fail->('non-numeric answer') if $ans !~ /^\d+$/;
        # Explicit: bare 0 is never a valid sum (operands start at 2+2)
        return $fail->('zero answer') if $ans + 0 == 0;
        return $fail->('wrong answer') if ($ans + 0) != ($expected + 0);

        $clear_challenge->();
    }

    return '';
}


# ======================================================================
# HelpDesk anti-spam layers (branch helpdesk-spam work on `helpdesk`).
# All tunables live in comserv.conf <HelpDeskSpam>; see _hs_cfg defaults.
# ======================================================================

my %HS_DEFAULTS = (
    metadata_enabled     => 1,
    real_ip_enabled      => 1,
    ip_rate_enabled      => 1,
    ip_rate_per_hour     => 5,
    fill_token_enabled   => 1,
    min_fill_seconds     => 4,
    max_fill_seconds     => 7200,
    turnstile_enabled    => 0,
    turnstile_site_key   => '',
    turnstile_secret     => '',
    quarantine_enabled   => 1,
    quarantine_threshold => 5,
    classifier_enabled   => 0,
    classifier_min_score => 2,
    classifier_provider  => 'ollama',
    classifier_url       => 'http://127.0.0.1:11434/api/generate',
    classifier_model     => 'qwen2.5:3b',
    classifier_timeout   => 8,
);

sub _hs_cfg {
    my ($self, $c, $key) = @_;
    my $cfg = (ref $c && $c->can('config')) ? ($c->config->{HelpDeskSpam} || {}) : {};
    return exists $cfg->{$key} && defined $cfg->{$key} ? $cfg->{$key} : $HS_DEFAULTS{$key};
}

# --- Layer 2: real client IP -------------------------------------------
my @HS_CF_V4 = qw(173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22
    141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20
    197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13
    104.24.0.0/14 172.64.0.0/13 131.0.72.0/22);
my @HS_CF_V6 = qw(2400:cb00: 2606:4700: 2803:f800: 2405:b500: 2405:8100: 2a06:98c0: 2a06:98c1: 2c0f:f248:);

sub _hs_ip4_in_cidr {
    my ($ip, $cidr) = @_;
    my ($net, $bits) = split m{/}, $cidr;
    my @i = split /\./, $ip;  my @n = split /\./, $net;
    return 0 unless @i == 4 && @n == 4;
    my $iv = ($i[0] << 24) | ($i[1] << 16) | ($i[2] << 8) | $i[3];
    my $nv = ($n[0] << 24) | ($n[1] << 16) | ($n[2] << 8) | $n[3];
    my $mask = $bits == 0 ? 0 : (0xFFFFFFFF << (32 - $bits)) & 0xFFFFFFFF;
    return (($iv & $mask) == ($nv & $mask)) ? 1 : 0;
}

sub _hs_trusted_proxy {
    my ($self, $addr) = @_;
    return 0 unless defined $addr && length $addr;
    $addr =~ s/^::ffff://i;
    return 1 if $addr eq '127.0.0.1' || $addr eq '::1';
    if ($addr =~ /^\d+\.\d+\.\d+\.\d+$/) {
        for my $cidr (@HS_CF_V4) { return 1 if _hs_ip4_in_cidr($addr, $cidr) }
        return 0;
    }
    my $lc = lc $addr;
    for my $p (@HS_CF_V6) { return 1 if CORE::index($lc, $p) == 0 }
    return 0;
}

# Pure version for tests: ($remote_addr, $cf_header, $xff_header)
sub _hs_pick_client_ip {
    my ($self, $addr, $cf, $xff) = @_;
    $addr //= '';
    return $addr unless $self->_hs_trusted_proxy($addr);
    for my $cand ($cf, (defined $xff ? (split /\s*,\s*/, $xff)[0] : undef)) {
        next unless defined $cand;
        $cand =~ s/^\s+|\s+$//g;
        return $cand if $cand =~ /^[0-9a-fA-F:.]{3,45}$/;
    }
    return $addr;
}

sub _client_ip {
    my ($self, $c) = @_;
    my $addr = $c->req->address // '';
    return $addr unless $self->_hs_cfg($c, 'real_ip_enabled');
    return $self->_hs_pick_client_ip($addr,
        scalar $c->req->header('CF-Connecting-IP'),
        scalar $c->req->header('X-Forwarded-For'));
}

sub _hs_ip_rate_file {
    my ($self, $c) = @_;
    my $dir = '/tmp/comserv_hd_public_rate_ip';
    mkdir $dir unless -d $dir;
    (my $ip = $self->_client_ip($c) || 'unknown') =~ s/[^0-9A-Za-z.:_-]/_/g;
    $ip =~ s/:/_/g;
    return "$dir/$ip";
}

sub _hs_ip_rate_exceeded {
    my ($self, $c) = @_;
    return 0 unless $self->_hs_cfg($c, 'ip_rate_enabled');
    my $f = $self->_hs_ip_rate_file($c);
    open my $fh, '<', $f or return 0;
    my $now = time;
    my @recent = grep { /^\d+$/ && $_ > $now - 3600 } map { chomp; $_ } <$fh>;
    close $fh;
    return @recent >= $self->_hs_cfg($c, 'ip_rate_per_hour') ? 1 : 0;
}

sub _hs_ip_rate_record {
    my ($self, $c) = @_;
    return unless $self->_hs_cfg($c, 'ip_rate_enabled');
    my $f = $self->_hs_ip_rate_file($c);
    my $now = time;
    my @keep;
    if (open my $in, '<', $f) { @keep = grep { /^\d+$/ && $_ > $now - 3600 } map { chomp; $_ } <$in>; close $in }
    push @keep, $now;
    if (open my $out, '>', $f) { print $out join("\n", @keep), "\n"; close $out }
}

# --- Layer 1: ticket source metadata -----------------------------------
my $HS_BRANCH;
sub _hs_branch {
    return $HS_BRANCH if defined $HS_BRANCH;
    $HS_BRANCH = eval {
        require File::Basename;
        my $dir = File::Basename::dirname(__FILE__);
        my $b = `git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null`;
        chomp $b; $b;
    } || 'unknown';
    return $HS_BRANCH;
}

sub _hs_metadata_hash {
    my ($self, $c, %extra) = @_;
    my %m = (
        entry_path   => 'web_form',
        client_ip    => $self->_client_ip($c),
        remote_addr  => $c->req->address,
        user_agent   => scalar($c->req->user_agent),
        sitename     => $c->stash->{SiteName} || $c->session->{SiteName} || '',
        host         => scalar($c->req->header('Host')),
        branch       => _hs_branch(),
        fill_seconds => $c->stash->{hd_fill_seconds},
        spam_score   => undef,
        %extra,
    );
    return \%m;
}

sub _build_ticket_metadata {
    my ($self, $c, %extra) = @_;
    return undef unless $self->_hs_cfg($c, 'metadata_enabled');
    my $m = $self->_hs_metadata_hash($c, %extra);
    return JSON->new->canonical->encode($m);
}

# --- Layer 3: fill-time HMAC token -------------------------------------
my $HS_SECRET;
sub _hs_secret {
    my ($self, $c) = @_;
    my $s = $c ? $self->_hs_cfg($c, 'token_secret') : undef;
    return $s if defined $s && length $s;
    return $HS_SECRET if $HS_SECRET;
    my $file = ($ENV{HOME} || '/tmp') . '/.comserv/hd_token_secret';
    if (open my $fh, '<', $file) { $HS_SECRET = <$fh>; close $fh; chomp $HS_SECRET if $HS_SECRET }
    unless ($HS_SECRET) {
        $HS_SECRET = join '', map { sprintf '%02x', int rand 256 } 1 .. 32;
        if (open my $fh, '>', $file) { chmod 0600, $file; print $fh "$HS_SECRET\n"; close $fh }
    }
    return $HS_SECRET;
}

sub _hs_sign_token {
    my ($self, $secret, $ts, $sid) = @_;
    require Digest::SHA;
    return Digest::SHA::hmac_sha256_hex("$ts:" . ($sid // ''), $secret);
}

# Returns ('ok', $age) | ('bad', reason) | ('fast', $age) | ('expired', $age)
sub _hs_check_token {
    my ($self, $secret, $token, $sid, $now, $min, $max) = @_;
    return ('bad', 'missing') unless defined $token && $token =~ /^(\d+):([0-9a-f]{64})$/;
    my ($ts, $sig) = ($1, $2);
    return ('bad', 'signature') unless $sig eq $self->_hs_sign_token($secret, $ts, $sid);
    my $age = $now - $ts;
    return ('fast', $age)    if $age < $min;
    return ('expired', $age) if $max && $age > $max;
    return ('ok', $age);
}

sub _hs_issue_form_guards {
    my ($self, $c) = @_;
    $c->session->{hd_form_seen} = 1;   # force session creation so sessionid is stable
    my $sid = $c->sessionid // '';
    my $ts  = time;
    $c->stash(
        hd_fill_token      => "$ts:" . $self->_hs_sign_token($self->_hs_secret($c), $ts, $sid),
        turnstile_site_key => $self->_hs_turnstile_active($c) ? $self->_hs_cfg($c, 'turnstile_site_key') : '',
    );
}

# --- Layer 4: Cloudflare Turnstile -------------------------------------
sub _hs_turnstile_active {
    my ($self, $c) = @_;
    return 0 unless $self->_hs_cfg($c, 'turnstile_enabled');
    return 0 unless $self->_hs_cfg($c, 'turnstile_site_key') && $self->_hs_cfg($c, 'turnstile_secret');
    my $down = $c->session->{hd_turnstile_down} || 0;
    return 0 if $down && time - $down < 600;   # fall back to math for 10 min after an outage
    return 1;
}

# Returns 'ok' | 'fail' | 'error'
sub _hs_turnstile_verify {
    my ($self, $c) = @_;
    my $token = $c->req->params->{'cf-turnstile-response'} // '';
    return 'fail' if $token eq '';
    my $res = eval {
        require HTTP::Tiny;
        HTTP::Tiny->new(timeout => 5)->post_form(
            'https://challenges.cloudflare.com/turnstile/v0/siteverify',
            { secret => $self->_hs_cfg($c, 'turnstile_secret'), response => $token,
              remoteip => $self->_client_ip($c) });
    };
    return 'error' if $@ || !$res || !$res->{success};
    my $j = eval { JSON->new->decode($res->{content}) };
    return 'error' unless ref $j eq 'HASH';
    return $j->{success} ? 'ok' : 'fail';
}

# --- Layer 5: spam score -----------------------------------------------
# Pure: ($subject, $body, $email, $is_guest) -> ($score, \@reasons)
sub _spam_score {
    my ($self, $subject, $body, $email, $is_guest) = @_;
    require Comserv::Util::SpamGuard;
    return Comserv::Util::SpamGuard->score($subject, $body, $email, $is_guest);
}

# --- Layer 6: optional AI classifier -----------------------------------
# Returns 'spam' | 'ham' | undef (unavailable -> allow)
sub _hs_classify {
    my ($self, $c, $subject, $body) = @_;
    my $model = $self->_hs_cfg($c, 'classifier_model');
    my $prompt = "You are a spam filter for a small IT company's help desk. "
        . "Reply with exactly one word: SPAM or HAM.\n\nSubject: " . substr($subject // '', 0, 300)
        . "\nMessage: " . substr($body // '', 0, 2000) . "\n\nAnswer:";
    my $t0 = time;
    my ($verdict, $err, $j);
    eval {
        require HTTP::Tiny;
        my $res = HTTP::Tiny->new(timeout => $self->_hs_cfg($c, 'classifier_timeout'))->post(
            $self->_hs_cfg($c, 'classifier_url'),
            { headers => { 'Content-Type' => 'application/json' },
              content => JSON->new->encode({ model => $model, prompt => $prompt, stream => JSON::false(),
                                             options => { temperature => 0 } }) });
        die "HTTP $res->{status}\n" unless $res->{success};
        $j = JSON->new->decode($res->{content});
        my $out = uc($j->{response} // '');
        $verdict = $out =~ /SPAM/ ? 'spam' : $out =~ /HAM/ ? 'ham' : undef;
        1;
    } or $err = $@ || 'unknown';
    eval {
        $c->model('AI')->log_usage($c,
            provider          => $self->_hs_cfg($c, 'classifier_provider'),
            model             => $model,
            prompt_tokens     => ($j && $j->{prompt_eval_count}) || 0,
            completion_tokens => ($j && $j->{eval_count}) || 0,
            duration_ms       => int((time - $t0) * 1000),
            request_type      => 'helpdesk_spam',
            status            => $err ? 'error' : 'success',
            error_message     => $err,
            metadata          => { source => 'helpdesk_spam', sitename => $c->stash->{SiteName} || '',
                                   branch => _hs_branch(), verdict => $verdict },
        );
    };
    return $verdict;
}

# --- Layer 5: quarantine admin + spam / not spam (Shanta, Dec 22 2026) -----
# Staff marks live on the ticket: status 'spam' plus metadata spam_feedback
# { label => spam|not_spam, by, at (UTC), from => previous status, source }.
# SpamGuard reads those marks to learn wording (SpamGuard::learned_words_from_schema).
# None of these actions deletes a ticket or emails anyone.

sub _hs_epoch_to_utc {
    my ($self, $at) = @_;
    return $at unless defined $at && $at =~ /^\d{9,11}$/;
    my @t = gmtime($at);
    return sprintf('%04d-%02d-%02d %02d:%02d:%02d', $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0]);
}

sub _hs_meta_decode {
    my ($self, $json) = @_;
    my $m = eval { JSON->new->decode($json || '{}') };
    return (ref $m eq 'HASH') ? $m : {};
}

# Record a spam / not_spam mark in metadata, keeping a short history.
sub _hs_record_spam_mark {
    my ($self, $c, $m, $label, $from, $source) = @_;
    my $entry = { label => $label, by => ($c->session->{username} || 'staff'),
                  at => Comserv::Util::AppTime->now_utc, from => $from, source => $source };
    my $hist = ref $m->{spam_feedback_history} eq 'ARRAY' ? $m->{spam_feedback_history} : [];
    push @$hist, $entry;
    splice @$hist, 0, @$hist - 20 if @$hist > 20;
    $m->{spam_feedback_history} = $hist;
    $m->{spam_feedback} = $entry;
    return $entry;
}

sub _hs_review_rows {
    my ($self, $tickets) = @_;
    return map {
        my $m = $self->_hs_meta_decode($_->metadata);
        for my $k (qw(spam_feedback quarantine_review)) {
            if (ref $m->{$k} eq 'HASH') {
                $m->{$k} = { %{ $m->{$k} }, at => $self->_hs_epoch_to_utc($m->{$k}{at}) };
            }
        }
        { ticket => $_, meta => $m }
    } @$tickets;
}

sub admin_quarantine :Chained('base') :PathPart('admin/quarantine') :Args(0) {
    my ($self, $c) = @_;
    $self->_require_admin($c);
    my (@tickets, @spam);
    my $err;
    eval {
        my $rs = $c->model('DBEncy')->schema->resultset('SupportTicket');
        @tickets = $rs->search(
            { status => 'quarantine' }, { order_by => { -desc => 'created_at' }, rows => 200 })->all;
        @spam = $rs->search(
            { status => 'spam' }, { order_by => { -desc => 'updated_at' }, rows => 500 })->all;
        1;
    } or $err = $@;
    my @rows      = $self->_hs_review_rows(\@tickets);
    my @spam_rows = $self->_hs_review_rows(\@spam);

    my (@learned, $learn_stats);
    eval {
        require Comserv::Util::SpamGuard;
        my $SG = 'Comserv::Util::SpamGuard';
        my $learned = $SG->learned_words_from_schema($c->model('DBEncy')->schema, fresh => 1);
        $learn_stats = $SG->learned_stats;
        @learned = map { { word => $_, %{ $learned->{$_} } } }
            sort { $learned->{$b}{spam} <=> $learned->{$a}{spam} || $a cmp $b } keys %$learned;
        1;
    };

    $c->stash(
        template    => 'CSC/HelpDesk/admin_quarantine.tt',
        title       => 'HelpDesk Quarantine',
        rows        => \@rows,
        spam_rows   => \@spam_rows,
        learned     => \@learned,
        learn_stats => $learn_stats || {},
        learned_cap => do { require Comserv::Util::SpamGuard; Comserv::Util::SpamGuard->learned_cap },
        success_msg => delete $c->flash->{hd_q_msg},
        error_msg   => ($err ? "Error loading quarantine: $err" : undef),
    );
    $c->forward($c->view('TT'));
}

sub admin_quarantine_act :Chained('base') :PathPart('admin/quarantine') :Args(2) {
    my ($self, $c, $act, $id) = @_;
    $self->_require_admin($c);
    my $msg;
    if (uc($c->req->method || '') ne 'POST' || $id !~ /^\d+$/ || $act !~ /^(?:release|spam|not_spam)$/) {
        $msg = 'Invalid request.';
    } else {
        eval {
            my $t = $c->model('DBEncy')->schema->resultset('SupportTicket')->find($id)
                or die "not found\n";
            my $m = $self->_hs_meta_decode($t->metadata);
            my $status = $t->status // '';
            if ($act eq 'release') {
                die "ticket is not in quarantine\n" unless $status eq 'quarantine';
                $m->{quarantine_review} = { action => $act, by => $c->session->{username}, at => time };
                $m->{quarantine} = 0;
                $t->update({ status => 'open', metadata => JSON->new->canonical->encode($m) });
                $msg = $t->ticket_number . ' released to the open queue.';
                $self->_fire_ticket_webhook($c, event => 'ticket.created', change => 'released', ticket => $t);
            } elsif ($act eq 'spam') {
                die "ticket is already marked spam\n" if $status eq 'spam';
                $m->{quarantine_review} = { action => $act, by => $c->session->{username}, at => time }
                    if $status eq 'quarantine';
                $self->_hs_record_spam_mark($c, $m, 'spam', $status, 'quarantine_page');
                $m->{spam} = 1;
                $m->{quarantine} = 0;
                $t->update({ status => 'spam', metadata => JSON->new->canonical->encode($m) });
                $msg = $t->ticket_number . ' marked as spam (kept, not deleted). Undo with Not spam below.';
            } else {    # not_spam: undo a spam mark
                die "ticket is not marked spam\n" unless $status eq 'spam';
                # Undo: back to the open queue the way Release does it, no email.
                $self->_hs_record_spam_mark($c, $m, 'not_spam', $status, 'quarantine_page');
                $m->{spam} = 0;
                $m->{quarantine} = 0;
                $t->update({ status => 'open', metadata => JSON->new->canonical->encode($m) });
                $msg = $t->ticket_number . ' marked not spam and returned to the open queue.';
                $self->_fire_ticket_webhook($c, event => 'ticket.created', change => 'released', ticket => $t);
            }
            require Comserv::Util::SpamGuard;
            Comserv::Util::SpamGuard->clear_learned_cache;
            1;
        } or $msg = "Action failed: $@";
    }
    $c->flash->{hd_q_msg} = $msg;
    $c->res->redirect($c->uri_for('/HelpDesk/admin/quarantine'));
}

# Status a ticket returns to after Not spam on the ticket page: its status
# before it was marked spam, except 'quarantine', which becomes 'open' (staff
# said it is not spam, so it must not go back to quarantine).
sub _hs_not_spam_back_status {
    my ($self, $fb) = @_;
    if (ref $fb eq 'HASH' && ($fb->{source} // '') eq 'ticket_page'
        && ($fb->{from} // '') =~ /^(?:open|in_progress|awaiting_response|resolved|closed)$/) {
        return $fb->{from};
    }
    return 'open';
}

# Staff ticket page: mark an ordinary ticket as spam (spam that slipped through),
# or undo that with Not spam. POST only, staff only, no email.
sub ticket_spam_mark :Chained('ticket_base') :PathPart('spam_mark') :Args(2) {
    my ($self, $c, $act, $ticket_number) = @_;
    unless ($self->_is_staff($c)) {
        $c->flash->{error_msg} = "You don't have permission to do that.";
        $c->res->redirect($c->uri_for('/HelpDesk'));
        return;
    }
    my $back = $c->uri_for('/HelpDesk/ticket/view/' . $ticket_number);
    if (uc($c->req->method || '') ne 'POST' || $act !~ /^(?:spam|not_spam)$/) {
        $c->flash->{error_msg} = 'Invalid request.';
        $c->res->redirect($back);
        return;
    }
    eval {
        my $t = $c->model('DBEncy')->schema->resultset('SupportTicket')->find({ ticket_number => $ticket_number })
            or die "ticket not found\n";
        my $m = $self->_hs_meta_decode($t->metadata);
        my $status = $t->status // '';
        if ($act eq 'spam') {
            die "ticket is already marked spam\n" if $status eq 'spam';
            $self->_hs_record_spam_mark($c, $m, 'spam', $status, 'ticket_page');
            $m->{spam} = 1;
            $m->{quarantine} = 0 if $status eq 'quarantine';
            $t->update({ status => 'spam', metadata => JSON->new->canonical->encode($m) });
            $c->flash->{success_msg} = 'Ticket marked as spam (kept, not deleted). It is listed under Spam on the quarantine page.';
        } else {
            die "ticket is not marked spam\n" unless $status eq 'spam';
            my $back_status = $self->_hs_not_spam_back_status($m->{spam_feedback});
            $self->_hs_record_spam_mark($c, $m, 'not_spam', $status, 'ticket_page');
            $m->{spam} = 0;
            $m->{quarantine} = 0;
            $t->update({ status => $back_status, metadata => JSON->new->canonical->encode($m) });
            $c->flash->{success_msg} = "Ticket marked not spam and set back to $back_status.";
        }
        require Comserv::Util::SpamGuard;
        Comserv::Util::SpamGuard->clear_learned_cache;
        1;
    } or do {
        (my $e = $@) =~ s/\s+$//;
        $c->flash->{error_msg} = "Spam mark failed: $e";
    };
    $c->res->redirect($back);
}

# Learned-word scoring for new submissions. Never dies: on any failure the
# verdict is unchanged, so learning can never block a submission.
sub _apply_learned_spam {
    my ($self, $c, $v, $subject, $body, $threshold) = @_;
    eval {
        require Comserv::Util::SpamGuard;
        my $SG = 'Comserv::Util::SpamGuard';
        my $learned = $SG->learned_words_from_schema($c->model('DBEncy')->schema);
        $SG->apply_learned($v, $subject, $body, $learned, $threshold);
        1;
    };
    return $v;
}

sub _apply_learned_spam_score {
    my ($self, $c, $score, $reasons, $subject, $body, $threshold) = @_;
    my $v = { score => $score, reasons => $reasons, quarantine => 0 };
    $self->_apply_learned_spam($c, $v, $subject, $body, $threshold);
    return ($v->{score}, $v->{reasons});
}

=head2 _fire_ticket_webhook

Soft-fail notify to Grok Bot HelpDesk change webhook. Never raises to caller.

=cut

sub _fire_ticket_webhook {
    my ($self, $c, %args) = @_;
    eval {
        Comserv::Util::HelpDeskWebhook->notify_ticket_change($c, %args);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_fire_ticket_webhook',
            "Webhook notify swallowed: $@");
    }
    return 1;
}

sub _notify_contact_admins {
    my ($self, $c, %args) = @_;
    $self->_notify_site_admins($c,
        site_name => $args{site_name},
        subject   => $args{subject},
        body      => $args{body},
        event     => 'contact_form',
    );
}

sub _notify_site_admins {
    my ($self, $c, %args) = @_;
    my $ticket    = $args{ticket};
    my $subject   = $args{subject}   or return;
    my $body      = $args{body}      or return;
    my $event     = $args{event}     || 'ticket_event';
    my $site_name = $args{site_name}
        || (defined $ticket ? (eval { $ticket->site_name } || '') : '')
        || '';
    return unless $ticket || $site_name;

    my $schema    = $c->model('DBEncy')->schema;

    my @admin_emails;
    eval {
        my $site_rec = $schema->resultset('Site')->search(
            { name => $site_name }, { rows => 1 })->first;

        if ($site_rec) {
            my @usr_roles = $schema->resultset('UserSiteRole')->search(
                {
                    site_id   => $site_rec->id,
                    role      => [qw(admin helpdesk)],
                    is_active => 1,
                },
                { prefetch => 'user' }
            )->all;

            for my $ur (@usr_roles) {
                my $email = eval { $ur->user->email } || '';
                push @admin_emails, $email if $email && $email =~ /\@/;
            }
        }

        if (!@admin_emails) {
            my @global_admins = $schema->resultset('User')->search(
                { roles => { -like => '%admin%' } },
                { columns => ['email'] }
            )->all;
            @admin_emails = map { $_->email || () } @global_admins;
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_notify_site_admins',
            "Error finding admin emails: $@");
    }

    @admin_emails = do { my %seen; grep { $_ && !$seen{$_}++ } @admin_emails };

    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $event,
        "HelpDesk alert [$site_name]: $subject (notifying " . scalar(@admin_emails) . " admin(s))");

    for my $to (@admin_emails) {
        eval { $c->model('Mail')->send_email($c, $to, $subject, $body) };
        $self->logging->log_with_details($c, $@ ? 'error' : 'info', __FILE__, __LINE__, $event,
            $@ ? "Admin notify email to $to failed: $@" : "Admin notify email sent to $to");
    }
}

sub default :Chained('base') :PathPart('') :Args {
    my ($self, $c) = @_;
    
    my $path = join('/', @{$c->req->args});
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'default', 
        "Invalid HelpDesk path: $path");
    
    # Forward to the index action
    $c->stash(
        template => 'CSC/HelpDesk.tt',
        error_msg => "The requested HelpDesk page was not found: $path"
    );
    
    # Push debug message to stash
    push @{$c->stash->{debug_msg}}, "Invalid HelpDesk path: $path, forwarded to index";
    
    # Explicitly forward to the TT view
    $c->forward($c->view('TT'));
}

__PACKAGE__->meta->make_immutable;

1;