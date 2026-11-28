package Comserv::Util::HealthKitchen::IntakeSite;

# Which site an intake write belongs to (todo #2843). Health Kitchen code reads
# the site from $c->stash->{SiteName} (else the session). My day shows todos from
# several sites, so a slot check-off may carry a "sitename" param (the todo's
# site). It is honoured only when the caller has access to that site (an active,
# unexpired user_site_roles row for it, or a global admin/developer); anything
# else -- missing, malformed, unknown, or not theirs -- falls back to the
# current site. with_site() lends the chosen site to the existing code for the
# duration of the call, then restores it.

use strict;
use warnings;
use Comserv::Util::AccessCheck;

sub current {
    my ( $class, $c ) = @_;
    return $c->stash->{SiteName} || $c->session->{SiteName};
}

sub resolve {
    my ( $class, $c, $want ) = @_;
    my $cur = $class->current($c);
    return $cur unless defined $want && !ref $want && $want =~ /\A[A-Za-z0-9_.\- ]{1,64}\z/;
    return $cur if defined $cur && lc $cur eq lc $want;
    my $AC = 'Comserv::Util::AccessCheck';
    return $cur if $AC->is_no_rights_site($want);
    my $uid = $c->session->{user_id} or return $cur;
    my $schema = $c->model('DBEncy');
    my $site = eval { $schema->resultset('Site')->search( { name => $want } )->first } or return $cur;
    my $name = $site->name // return $cur;
    return $cur if lc $name ne lc $want;           # exact name (case-insensitive), never a fuzzy match
    my $stored = $AC->stored_roles( $schema, $uid ) || [];
    return $name if grep { my $r = $_; grep { $_ eq $r } @Comserv::Util::AccessCheck::PASS_ROLES } @$stored;
    my $roles = $AC->site_roles( $schema, $uid, $name ) || [];
    return @$roles ? $name : $cur;
}

sub with_site {
    my ( $class, $c, $want, $code ) = @_;
    my $site = $class->resolve( $c, $want );
    return $code->() unless defined $site && length $site;
    my $st = $c->stash;
    local $st->{SiteName} = $site;
    return $code->();
}

1;
