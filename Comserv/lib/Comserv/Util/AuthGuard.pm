package Comserv::Util::AuthGuard;

use strict;
use warnings;

=head1 NAME

Comserv::Util::AuthGuard - Shared role / login guards for Comserv controllers

=head1 DESCRIPTION

Single home for the admin-role and "must be logged in" checks that were
previously copy-pasted into several controllers (Shop, CustomerOrder,
Currency, Membership, Membership::Admin, Payment).  Call every function
fully qualified:

    return Comserv::Util::AuthGuard::require_login($c);
    return Comserv::Util::AuthGuard::is_admin($c, site_admin => 1);

No Moose, no imports, no exports: this module holds no state and depends only
on the passed-in Catalyst context.

=head1 KNOWN INCONSISTENCY

There are historically two different admin checks in this codebase and both are
preserved verbatim below (as two documented options) so that no caller's
behaviour changes:

  1. C<site_admin> - requires a username and accepts the roles C<admin> or
     C<site_admin> (case-insensitive, exact match on a string value or an array
     element).  Used by Currency, Membership and Membership::Admin.
  2. C<owner> - accepts only the role C<admin> (array element exact-lc match, or
     a C<\badmin\b> regex on a string) and, WITHOUT requiring a username,
     additionally returns true for the hardcoded username C<Shanta>.
     Used by Shop and CustomerOrder.

These two policies disagree (Shanta is not necessarily in the admin role; a
site_admin is not honoured by the shop/customer-order guard).  The split is a
known inconsistency that is awaiting an explicit decision; do not silently
unify them.  Both are reproduced exactly as the controllers had them.

=cut

# ---------------------------------------------------------------------------
# require_login($c) -> 1 | 0
#
# Exact previous body (Currency::_require_login / Payment::_require_login):
# returns 1 when a session username is set; otherwise records the post-login
# redirect, sets a flash error, redirects to /user/login and returns 0.
# ---------------------------------------------------------------------------
sub require_login {
    my ($c) = @_;
    unless ($c->session->{username}) {
        $c->session->{post_login_redirect} = $c->req->uri->as_string;
        $c->flash->{error_msg} = 'Please log in to continue.';
        $c->response->redirect($c->uri_for('/user/login'));
        return 0;
    }
    return 1;
}

# ---------------------------------------------------------------------------
# is_admin($c, %opt) -> 0 | 1
#
# Options (mutually exclusive in practice; neither = plain 'admin' role test):
#
#   site_admin => 1
#       Day-one Currency/Membership/Membership::Admin behaviour, verbatim:
#         * return 0 unless $c->session->{username} (username required);
#         * roles may be an ARRAY ref -> true if any element has
#           lc($_) eq 'admin' || lc($_) eq 'site_admin';
#         * roles may be a plain string   -> true only if the WHOLE string
#           lc()'s to exactly 'admin' or 'site_admin'.  (Note: a
#           "admin, site_admin" string does NOT match in this variant - that
#           is the original behaviour, kept as-is.)
#
#   owner => 1
#       Day-one Shop/CustomerOrder behaviour, verbatim:
#         * roles ARRAY ref -> true if any element has lc($_) eq 'admin';
#         * roles plain string -> true if it matches /\badmin\b/i;
#         * additionally returns 1 when ($c->session->{username} // '') eq
#           'Shanta'.  No username is required up front.
#         (No 'site_admin' role is accepted here.)
#
#   (no option)
#       Same role matching as C<owner> minus the Shanta shortcut: ARRAY
#       element lc eq 'admin', or string =~ /\badmin\b/i.
# ---------------------------------------------------------------------------
sub is_admin {
    my ($c, %opt) = @_;

    if ($opt{site_admin}) {
        # --- Currency / Membership / Membership::Admin variant (verbatim) ---
        return 0 unless $c->session->{username};
        my $roles = $c->session->{roles};
        if (ref $roles eq 'ARRAY') {
            return 1 if grep { lc($_) eq 'admin' || lc($_) eq 'site_admin' } @$roles;
        } elsif ($roles) {
            return 1 if lc($roles) eq 'admin' || lc($roles) eq 'site_admin';
        }
        return 0;
    }

    # --- plain role test (shared by the owner variant below) ---
    my $roles = $c->session->{roles} // [];
    my $is_admin = 0;
    if (ref($roles) eq 'ARRAY') {
        $is_admin = grep { lc($_) eq 'admin' } @$roles;
    } elsif (!ref($roles) && $roles) {
        $is_admin = ($roles =~ /\badmin\b/i) ? 1 : 0;
    }

    if ($opt{owner}) {
        # --- Shop / CustomerOrder variant (verbatim) ---
        $is_admin ||= 1 if ($c->session->{username} // '') eq 'Shanta';
    }

    return $is_admin;
}

1;
