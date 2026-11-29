package Comserv::Util::HealthKitchen::ApiAuth;

# Who is calling a HealthKitchen JSON endpoint (todo #2843).
#
#   1. A logged-in session (browser or Android cookie login) -- unchanged.
#   2. else an "Authorization: Bearer <token>" api_tokens row (same tokens and
#      scope columns the todo API uses): the token acts AS ITS USER.
#
# Token scope (api_tokens.scope_sites / scope_modules / scope_actions, comma
# lists, '*' = any, empty = inherit the user's rights -- see Util::AccessCheck):
#   module  healthkitchen
#   action  read    for GET
#           update  for POST (slot start/stop/done, drink out, meal out, make)
# Failures: 401 (no / bad token), 403 (revoked, expired, inactive user, scope).
# Tokens and secrets are never logged or returned.
#
# run_as() lends the token user to the existing HealthKitchen code, which reads
# $c->session->{user_id}/{username}/{roles}: the keys are localised for the
# duration of the call and removed again, so a token never creates a login.

use strict;
use warnings;
use Comserv::Util::ApiTokenValidator;
use Comserv::Util::AccessCheck;

our $MODULE = 'healthkitchen';

sub _fail {
    my ( $status, $code, $error, $extra ) = @_;
    return { ok => 0, status => $status, code => $code, error => $error, %{ $extra || {} } };
}

sub action_for_method { ( $_[1] // '' ) =~ /\A(?:GET|HEAD)\z/i ? 'read' : 'update' }

sub _in {
    my ( $list, $want ) = @_;
    return 1 unless $list;                       # empty scope = inherit
    return scalar grep { $_ eq '*' || $_ eq lc $want } @$list;
}

# Scope hash (scope_sites/scope_modules/scope_actions/_scope_error) vs site + action.
sub scope_error {
    my ( $class, $scope, $site, $action ) = @_;
    return undef unless $scope;
    return [ 403, 'token_scope_error', 'Token scope could not be read; try again later' ]
        if $scope->{_scope_error};
    my $AC = 'Comserv::Util::AccessCheck';
    return [ 403, 'token_scope', "Token scope does not include site '$site'" ]
        unless _in( $AC->parse_scope( $scope->{scope_sites} ), $site );
    return [ 403, 'token_scope', "Token scope does not include module '$MODULE'" ]
        unless _in( $AC->parse_scope( $scope->{scope_modules} ), $MODULE );
    return [ 403, 'token_scope', "Token scope does not include action '$action'" ]
        unless _in( $AC->parse_scope( $scope->{scope_actions} ), $action );
    return undef;
}

# { ok => 1, via, user_id, username, roles } or { ok => 0, status, code, error }.
sub identify {
    my ( $class, $c, %o ) = @_;
    my $action = $o{action} || $class->action_for_method( $c->req->method );

    my $s = $c->session || {};
    return { ok => 1, via => 'session', user_id => $s->{user_id}, username => $s->{username} }
        if $s->{username} && $s->{user_id};

    my $auth = $c->req->header('Authorization') // '';
    # No credentials at all keeps the dashboard's original 401 body (code not_authenticated).
    return _fail( 401, 'not_authenticated', 'Not authenticated. Please log in first, or send Authorization: Bearer <token>.' )
        unless $auth =~ /\ABearer\s+\S/;

    my $v = Comserv::Util::ApiTokenValidator->validate_from_request($c);
    unless ( $v && $v->{valid} ) {
        my $code = $v && $v->{code} ? $v->{code} : 401;
        return $code == 403 ? _fail( 403, 'forbidden', $v->{error} )
             : $code == 500 ? _fail( 500, 'auth_error', 'Authentication system error' )
             :                _fail( 401, 'unauthorized', ( $v && $v->{error} ) || 'Authentication required' );
    }

    my $schema = $c->model('DBEncy');
    my $row    = eval { $schema->resultset('ApiToken')->find( $v->{api_token_id} ) };
    my $user   = $row ? eval { $row->user } : undef;
    return _fail( 403, 'forbidden', 'Token user not found' ) unless $user;
    return _fail( 403, 'forbidden', 'Token user is not active' ) if lc( $user->status // '' ) ne 'active';

    my $site  = $c->stash->{SiteName} || 'CSC';
    my $scope = Comserv::Util::AccessCheck->token_scope( $schema, $row->id );
    if ( my $e = $class->scope_error( $scope, $site, $action ) ) {
        return _fail( @$e );
    }
    return {
        ok => 1, via => 'token', token_id => $row->id,
        user_id => $user->id, username => $user->username,
        roles => Comserv::Util::AccessCheck->roles_list( $user->roles ),
    };
}

# Run $code->() with the identity visible to code that reads the session.
sub run_as {
    my ( $class, $c, $id, $code ) = @_;
    return $code->() if !$id || ( $id->{via} // '' ) ne 'token';
    my $s = $c->session;
    local $s->{user_id}  = $id->{user_id};
    local $s->{username} = $id->{username};
    local $s->{roles}    = $id->{roles};
    return $code->();
}

# Send the failure as JSON and detach (401 adds WWW-Authenticate).
sub reject {
    my ( $class, $c, $err ) = @_;
    require JSON::MaybeXS;
    $c->res->header( 'WWW-Authenticate' => 'Bearer' ) if $err->{status} == 401;
    $c->res->status( $err->{status} );
    $c->res->content_type('application/json; charset=utf-8');
    $c->res->body( JSON::MaybeXS::encode_json( { ok => 0, success => 0, error => $err->{error}, code => $err->{code} } ) );
    $c->detach;
}

1;
