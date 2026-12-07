package Comserv::Controller::Admin::CodeAudit;

use Moose;
use namespace::autoclean;
use File::Spec;
use JSON;
use Comserv::Util::AdminAuth;
use Comserv::Util::Logging;

BEGIN { extends 'Catalyst::Controller'; }

__PACKAGE__->config(namespace => 'admin/code_audit');

=head1 NAME

Comserv::Controller::Admin::CodeAudit - admin view of the recurring code audit register

=head1 DESCRIPTION

The security audit register holds file:line exploit detail, so it is deliberately NOT kept in
the repository. The audit writes it to a protected directory on the auditing host
(C<~/.comserv/codeguard/register/latest.json>, mode 0600) and this action is the only way to
read it from the app. Override the location with C<COMSERV_CODE_AUDIT_REGISTER>.

This is an HTML page, so it is gated by the same C<Comserv::Util::AdminAuth> check the rest of
the admin controllers use - never by a username comparison.

=cut

sub logging {
    my ($self) = @_;
    return Comserv::Util::Logging->instance();
}

sub admin_auth {
    my ($self) = @_;
    return Comserv::Util::AdminAuth->new();
}

sub auto :Private {
    my ($self, $c) = @_;

    unless ($self->admin_auth->check_admin_access($c, 'admin_code_audit')) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto',
            'Access denied: weekly code audit register requires admin');
        $c->response->redirect($c->uri_for('/'));
        return 0;
    }

    return 1;
}

=head2 index

Render the register. Degrades to an explanation, never to a 500, when the file is absent on
this host (the production image will not have one).

=cut

sub index :Path('/admin/code_audit') :Args(0) {
    my ($self, $c) = @_;

    my $path = $ENV{COMSERV_CODE_AUDIT_REGISTER};
    if (!defined $path || !length $path) {
        my $home = $ENV{COMSERV_HOME} || $ENV{HOME} || '';
        $path = length $home
            ? File::Spec->catfile($home, '.comserv', 'codeguard', 'register', 'latest.json')
            : '/nonexistent/codeguard/register/latest.json';
    }

    my ($doc, $err);
    if (!-e $path) {
        $err = "No audit register on this host (looked for $path). The register is written by "
             . "the codeguard audit run, outside the repository, and is not deployed.";
    }
    elsif (!-r $path) {
        $err = "Audit register exists but is not readable by the web user ($path).";
    }
    else {
        my $raw = do {
            local $/;
            open(my $fh, '<', $path) or do { $err = "Cannot open $path: $!"; undef };
            $fh ? <$fh> : undef;
        };
        if (defined $raw && !defined $err) {
            my $decoded = eval { JSON->new->utf8->allow_nonref->decode($raw) };
            if ($@ || ref $decoded ne 'HASH') {
                $err = "Audit register is not readable as JSON: " . ($@ || 'not an object');
            }
            else {
                $doc = $decoded;
            }
        }
    }

    if ($err) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'index', $err);
    }
    else {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index',
            'Serving code audit register: ' . ($doc->{headline}{deploy} // '?')
            . ', ' . ($doc->{headline}{blocking} // '?') . ' blocking finding(s)');
    }

    $c->stash(
        register       => $doc,
        register_error => $err,
        register_path  => $path,
        template       => 'admin/code_audit/index.tt',
    );
}

__PACKAGE__->meta->make_immutable;

1;
