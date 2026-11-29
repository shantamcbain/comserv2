package Comserv::Controller::Api::HealthKitchen;
use Moose;
use namespace::autoclean;
use JSON::MaybeXS qw(encode_json);
use Comserv::Util::Logging;
use Comserv::Util::HealthKitchen::ApiAuth;
use Comserv::Util::HealthKitchen::AppDashboard;
use Comserv::Util::HealthKitchen::SlotApi;

BEGIN { extends 'Catalyst::Controller'; }

has 'logging' => ( is => 'ro', default => sub { Comserv::Util::Logging->instance } );

# POST /api/healthkitchen/slot  (todo #2843). Contract: see Util::HealthKitchen::SlotApi.
# Auth: session, or Bearer token with module healthkitchen + action update.
sub slot :Path('/api/healthkitchen/slot') :Args(0) {
    my ( $self, $c ) = @_;
    my $Auth = 'Comserv::Util::HealthKitchen::ApiAuth';
    if ( ( $c->req->method // '' ) ne 'POST' ) {
        $c->res->header( Allow => 'POST' );
        $Auth->reject( $c, { status => 405, code => 'method_not_allowed', error => 'Use POST.' } );
    }
    my $id = $Auth->identify( $c, action => 'update' );
    unless ( $id->{ok} ) {
        $self->logging->log_with_details( $c, 'warn', __FILE__, __LINE__, 'slot',
            "slot API refused ($id->{status} $id->{code}) from " . ( $c->req->address // '?' ) );
        $Auth->reject( $c, $id );
    }
    # A cookie session is CSRF-prone, so it must be same-origin (like /healthkitchen/slot_log).
    # A Bearer token is not sent by browsers on their own: no origin check.
    if ( $id->{via} eq 'session' ) {
        require Comserv::Util::OriginCheck;
        $Auth->reject( $c, { status => 403, code => 'cross_site', error => 'Request refused (cross-site).' } )
            unless Comserv::Util::OriginCheck->request_ok($c);
    }
    my $out = $Auth->run_as( $c, $id, sub {
        return { status => 403, body => { ok => 0, success => 0, code => 'no_access',
            error => 'Add Health Kitchen to your account to use this feature.' } }
            unless Comserv::Util::HealthKitchen::AppDashboard->allowed($c);
        my $r = eval {
            Comserv::Util::HealthKitchen::SlotApi->apply( $c, Comserv::Util::HealthKitchen::SlotApi->params($c) );
        };
        if ( my $err = $@ ) {
            $self->logging->log_with_details( $c, 'error', __FILE__, __LINE__, 'slot', "slot API failed: $err" );
            return { status => 500, body => { ok => 0, success => 0, code => 'server_error', error => 'Could not update Health Kitchen.' } };
        }
        return $r;
    } );
    $self->logging->log_with_details( $c, 'info', __FILE__, __LINE__, 'slot',
        "slot API $out->{status} via=$id->{via} user_id=$id->{user_id}" );
    $c->res->status( $out->{status} );
    $c->res->content_type('application/json; charset=utf-8');
    $c->res->body( encode_json( $out->{body} ) );
    $c->detach;
}

__PACKAGE__->meta->make_immutable;
1;
