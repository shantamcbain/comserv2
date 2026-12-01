package Comserv::Util::AppSessionAuth;

# Who is calling a read-only Android/app endpoint (context, server-info, nav links).
#
#   1. A logged-in Catalyst session (comserv_session on public hosts,
#      comserv_session_<port> on dev ports) — username from $c->session, or
#      $c->user if the session keys are incomplete.
#   2. else an "Authorization: Bearer <token>" api_tokens row, acting as its user.
#
# No LAN bypass: with neither credential the caller gets 401
# { success:0, error, code: not_authenticated }.
# Tokens are never logged or returned.

use strict;
use warnings;
use JSON qw(encode_json);
use Comserv::Util::ApiTokenValidator;

sub _roles_list {
    my ($raw) = @_;
    my @r = ref($raw) eq 'ARRAY' ? @$raw
          : (defined $raw && !ref($raw) ? split(/[\s,;|]+/, $raw) : ());
    return [ grep { length } map { lc } grep { defined && !ref } @r ];
}

sub _sitename {
    my ($c) = @_;
    my $name = '';
    eval { $name = $c->stash->{SiteName} if $c->can('stash') && $c->stash };
    $name = '' unless defined $name && length $name;
    if (!length $name) {
        eval { $name = $c->session->{SiteName} if $c->can('session') && $c->session };
        $name = '' unless defined $name && length $name;
    }
    return $name;
}

sub _from_user_obj {
    my ($user) = @_;
    return unless $user && ref $user;
    my $username = eval { $user->can('username') ? $user->username : undef };
    $username = eval { $user->get('username') } if !defined $username || $username eq '';
    return unless defined $username && length $username;
    my $user_id = eval { $user->can('id') ? $user->id : undef };
    $user_id = eval { $user->get('id') }       unless defined $user_id && $user_id ne '';
    $user_id = eval { $user->get('user_id') }  unless defined $user_id && $user_id ne '';
    my $roles = eval { $user->can('roles') ? $user->roles : undef };
    $roles = eval { $user->get('roles') } unless defined $roles;
    return {
        ok       => 1,
        via      => 'user',
        username => $username,
        user_id  => $user_id,
        roles    => _roles_list($roles),
    };
}

sub _fail {
    my ( $status, $code, $error ) = @_;
    return { ok => 0, status => $status, code => $code, error => $error };
}

# { ok => 1, via, username, user_id, roles, sitename } or
# { ok => 0, status, code, error }.
sub identify {
    my ( $class, $c ) = @_;

    # Do not create a session just to look for one.
    my $has_session = 1;
    if ( $c && $c->can('sessionid') ) {
        $has_session = $c->sessionid ? 1 : 0;
    }

    if ( $has_session && $c && $c->can('session') ) {
        my $s = $c->session || {};
        my $username = $s->{username};
        my $user_id  = $s->{user_id};
        my $roles    = _roles_list( $s->{roles} );
        my $session_has_identity = (defined $username && length $username)
            || (defined $user_id && $user_id ne '');
        if ( $session_has_identity ) {
            if ( ( !defined $username || $username eq '' || !@$roles )
                 && $c->can('user') )
            {
                my $from_user = _from_user_obj( eval { $c->user } );
                if ($from_user) {
                    $username = $from_user->{username} if !defined $username || $username eq '';
                    $user_id  = $from_user->{user_id}  if !defined $user_id  || $user_id  eq '';
                    $roles    = $from_user->{roles}    if !@$roles && $from_user->{roles};
                }
            }
            if ( defined $username && length $username ) {
                return {
                    ok       => 1,
                    via      => 'session',
                    username => $username,
                    user_id  => $user_id,
                    roles    => $roles,
                    sitename => _sitename($c),
                };
            }
        }
    }

    if ( $c && $c->can('user') ) {
        my $from_user = _from_user_obj( eval { $c->user } );
        if ($from_user) {
            $from_user->{sitename} = _sitename($c);
            return $from_user;
        }
    }

    my $auth = '';
    eval { $auth = $c->req->header('Authorization') // '' if $c && $c->can('req') && $c->req };
    if ( $auth =~ /\ABearer\s+\S/ ) {
        my $v = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ( $v && $v->{valid} ) {
            my $raw = ( $v && defined $v->{code} && !ref( $v->{code} ) && $v->{code} ne '' ) ? $v->{code} : 401;
            my $key = lc $raw;
            my $status = ( $key eq '403' || $key eq 'forbidden' ) ? 403
                       : ( $key eq '500' || $key eq 'auth_error' ) ? 500
                       : 401;
            return $status == 403 ? _fail( 403, 'forbidden', $v->{error} || 'Forbidden' )
                 : $status == 500 ? _fail( 500, 'auth_error', 'Authentication system error' )
                 :                  _fail( 401, 'unauthorized', ( $v && $v->{error} ) || 'Authentication required' );
        }
        my $row  = eval { $c->model('DBEncy')->resultset('ApiToken')->find( $v->{api_token_id} ) };
        my $user = $row ? eval { $row->user } : undef;
        return _fail( 403, 'forbidden', 'Token user not found' ) unless $user;
        return _fail( 403, 'forbidden', 'Token user is not active' )
            if lc( $user->status // '' ) ne 'active';
        return {
            ok       => 1,
            via      => 'token',
            username => $user->username,
            user_id  => $user->id,
            roles    => _roles_list( $user->roles ),
            sitename => _sitename($c),
        };
    }

    return _fail( 401, 'not_authenticated', 'Not authenticated. Please log in first.' );
}

# Send the failure as JSON and detach (401 adds WWW-Authenticate).
sub reject {
    my ( $class, $c, $err ) = @_;
    $err ||= _fail( 401, 'not_authenticated', 'Not authenticated. Please log in first.' );
    my $status = $err->{status} || 401;
    $c->res->header( 'WWW-Authenticate' => 'Bearer' ) if $status == 401;
    $c->res->status($status);
    $c->res->content_type('application/json; charset=utf-8');
    $c->res->body( encode_json( {
        success => 0,
        error   => $err->{error} || 'Not authenticated. Please log in first.',
        code    => $err->{code}  || 'not_authenticated',
    } ) );
    $c->detach;
}

1;
