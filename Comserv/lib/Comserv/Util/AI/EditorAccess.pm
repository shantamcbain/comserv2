package Comserv::Util::AI::EditorAccess;
# 2026-12-07 (AF-11, todo #2977, Shanta via NewsLetterMail): who may use the
# "Page & newsletter helper" in Chat with AI, for the CURRENT SiteName (editor or admin only).
#
# This is NOT the AI Editor (/ai2/editor, file editing). That stays developer/admin only
# (Controller::AI2::_ai2_require_editor_role). Here the content "editor" role gets
# AI help to make Pages and newsletter Draft issues, through the same Pages /
# Newsletter code the app screens use.
#
# Roles for a site = the user's STORED users.roles (global) + the active
# user_site_roles rows for this site (site_id NULL = all sites). The session list
# is not used: login merges the roles of the login site only, so it can be wrong
# for the site being served now. Any failure means "no roles" (fail closed).
#
# Shanta, Dec 7 2026: "only editors and admin should be able to see them". So the
# helper agent and all of its tools need the EDITOR or ADMIN role on the current
# site. The developer role alone is not enough (a developer who is also an editor
# or admin on the site is fine). One role list for every kind:
#   kind 'agent'      see/use the helper agent
#   kind 'page'       create_page
#   kind 'newsletter' create_newsletter_draft, list_feature_guides
use strict;
use warnings;
use Comserv::Util::RoleCheck ();

# Tests may replace this with sub { my ($c) = @_; return [ 'editor' ] }.
# (AF-12: RoleCheck honours this hook too.)
our $ROLE_LOOKUP;

# AF-12 (todo #2982): the role lists and the role lookup now live in
# Comserv::Util::RoleCheck (capability ai_page_newsletter_helper = editor, admin).
# This module only keeps its old interface, so callers and tests are unchanged.
# @ALLOWED is kept for reference; the decision is made by RoleCheck::can.
our @ALLOWED = qw(editor admin);
my %KIND = (
    agent      => \@ALLOWED,
    page       => \@ALLOWED,
    newsletter => \@ALLOWED,
);

sub kinds { return sort keys %KIND }

sub current_site {
    my ($class, $c) = @_;
    return Comserv::Util::RoleCheck::current_site($c);
}

sub logged_in {
    my ($class, $c) = @_;
    require Comserv::Util::AI::PageAccess;
    return Comserv::Util::AI::PageAccess->logged_in($c) ? 1 : 0;
}

# Lower-case roles the user holds on the current site. [] when not logged in,
# when the site is unknown, or when the lookup fails.
sub roles_for_site {
    my ($class, $c) = @_;
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = $ROLE_LOOKUP || $Comserv::Util::RoleCheck::ROLE_LOOKUP;
    return scalar Comserv::Util::RoleCheck::roles_for_site($c, $class->current_site($c));
}

sub can_use {
    my ($class, $c, $kind) = @_;
    $KIND{ $kind // '' } or return 0;      # unknown kind: refuse
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = $ROLE_LOOKUP || $Comserv::Util::RoleCheck::ROLE_LOOKUP;
    return Comserv::Util::RoleCheck::can($c, 'ai_page_newsletter_helper', $class->current_site($c)) ? 1 : 0;
}

1;
