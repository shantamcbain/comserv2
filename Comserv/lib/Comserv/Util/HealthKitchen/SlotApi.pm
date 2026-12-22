package Comserv::Util::HealthKitchen::SlotApi;

# POST /api/healthkitchen/slot -- check off a beverage / meal slot (todo #2843).
# Same writer as the HTML buttons (MealLog->slot_action -> hk_intake_log, which
# stays the source of truth; no todo is touched). Used by Comserv My day,
# Android and voice. Auth and the acting user come from Util::HealthKitchen::ApiAuth.
#
# Request (JSON body, or form fields):
#   slot       string  required  slot key from GET /api/healthkitchen/dashboard slots[].key
#   verb       string  required  start | stop | done   ("action" is accepted as an alias)
#   recipe_id  integer optional  one of that slot's own recipe cards (default: the first)
#   sitename   string  optional  the todo's site (My day). Used only if the caller has access to it
#                                (user_site_roles, or global admin/developer); else the current site.
#   Slot keys: the user's slots (morning_beverage, coffee_1, coffee_2, breakfast, supper by default,
#   or their own list), prep_* cards, and the My day blocks first_drink, breakfast, plate_1000,
#   plate_1700, happy_hour.
# It acts on TODAY in the caller's timezone, unless the caller passes date=YYYY-MM-DD
# (a card on another day, or the one-slot page from a reminder mail).
#
# Response (JSON):
#   200 { ok:1, success:1, verb, already:0|1, id, date, sitename, slot:{key,kind,label,title,start,end,done,started,duration,recipes} }
#       already:1 = nothing was written (start while running, done when already finished).
#       slot.started = HH:MM while a timer is open, else null; slot.done = 1 once finished.
#   400 { ok:0, success:0, code, error }  code: bad_request | unknown_slot | not_started
#   401/403 { ok:0, success:0, code, error }  see ApiAuth; 403 no_access = no Health Kitchen add-on;
#       403 cross_site = a cookie-session POST without a same-origin Origin/Referer (Bearer is exempt).
#   405 non-POST;  500 code log_failed (IntakeLog timing columns missing).

use strict;
use warnings;
use JSON::MaybeXS qw(decode_json);
use Comserv::Util::HealthKitchen::AppDashboard;
use Comserv::Util::HealthKitchen::MealLog;
use Comserv::Util::HealthKitchen::MealSlots;
use Comserv::Util::HealthKitchen::IntakeSite;
use Comserv::Util::AppTime;

sub params {
    my ( $class, $c ) = @_;
    my $p = { %{ $c->req->params || {} } };
    if ( ( $c->req->content_type // '' ) =~ m{json}i ) {
        my $fh = $c->req->body;
        my $raw = $fh ? do { local $/; scalar <$fh> } : '';
        my $d = length( $raw // '' ) ? eval { decode_json($raw) } : undef;
        $p = { %$p, %$d } if ref $d eq 'HASH';
    }
    return $p;
}

sub _err {
    my ( $status, $code, $error ) = @_;
    return { status => $status, body => { ok => 0, success => 0, code => $code, error => $error } };
}

sub _card {
    my ( $class, $c, $date, $key ) = @_;
    my $day = eval { Comserv::Util::HealthKitchen::MealSlots->day( $c, $date ) } || {};
    my ($card) = grep { ref $_ eq 'HASH' && ( $_->{key} // '' ) eq $key } @{ $day->{slots} || [] };
    return $card;
}

# Returns { status, body }. Caller has already authenticated and run_as() the user.
# Shared by /api/healthkitchen/slot (session or Bearer) and /healthkitchen/slot_log.
sub apply {
    my ( $class, $c, $p ) = @_;
    return Comserv::Util::HealthKitchen::IntakeSite->with_site( $c, $p->{sitename}, sub { $class->_apply( $c, $p ) } );
}

sub _apply {
    my ( $class, $c, $p ) = @_;
    my $key  = $p->{slot} // '';
    my $verb = lc( $p->{verb} // $p->{action} // '' );
    return _err( 400, 'bad_request', 'verb must be start, stop or done.' ) unless $verb =~ /\A(?:start|stop|done)\z/;
    return _err( 400, 'bad_request', 'slot is required.' ) unless $key =~ /\A[a-z][a-z0-9_]{0,31}\z/;
    my $rid = ( $p->{recipe_id} // '' ) =~ /\A\d+\z/ ? $p->{recipe_id} : undef;

    # The whole request acts on one day. A card that shows a past or future day
    # must read and write that day, not today, or Done writes a row the page
    # never showed and the returned state belongs to a different day.
    my $date = Comserv::Util::AppTime->today_ymd_for($c);
    $date = $p->{date} if Comserv::Util::AppTime->is_ymd( $p->{date} );
    my $ML = 'Comserv::Util::HealthKitchen::MealLog';
    my $st = $ML->slot_state( $c, $key, $date );

    # Start/Stop is a live timer, and a timer only exists today.
    if ( $verb ne 'done' && $date ne Comserv::Util::AppTime->today_ymd_for($c) ) {
        return _err( 400, 'bad_request', 'Start and Stop only apply to today.' );
    }

    # consume: an explicit 0 is the restaurant / ate-out case (log only). Absent means
    # "deduct when this slot has a recipe", which is what Done means for a home meal.
    my $consume = defined $p->{consume} ? ( $p->{consume} ? 1 : 0 ) : undef;

    my ( $already, $id, $deducted, $skipped ) = ( 0, undef, [], [] );
    if ( $verb eq 'done' ) {
        # ONE writer for Done: the consumption row and (when consume) the stock
        # deduction commit together. log_meal refuses a slot already finished today.
        my $res = $ML->log_meal( $c, {
            slot      => $key,
            date      => $date,
            consume   => ( defined $consume ? $consume : 1 ),
            recipe_id => $rid,
            batches   => $p->{batches},
            food_name => $p->{food_name},
            location  => $p->{location},
        } );
        unless ( $res->{ok} ) {
            # Map on the reason, never on a keyword that can appear in "Please log in".
            my $e = $res->{error} || 'Failed.';
            return _err( 401, 'not_authenticated', $e ) if $e =~ /Please log in/;
            return _err( 400, 'unknown_slot', $e )      if $e =~ /Unknown slot/;
            # A deduction that failed and rolled back is a conflict, not a server fault.
            return _err( 409, 'rolled_back', $e )       if $res->{rolled_back} || $e =~ /Nothing was recorded/;
            return _err( 400, 'bad_request', $e );
        }
        $already  = $res->{already} ? 1 : 0;
        $id       = $res->{id};
        $deducted = $res->{deducted} || [];
        $skipped  = $res->{skipped}  || [];
    }
    else {
        my $res = $ML->slot_action( $c, $verb, $key, { recipe_id => $rid } );
        unless ( $res->{ok} ) {
            my $e = $res->{error} || 'Failed.';
            return _err( 400, 'unknown_slot', $e )  if $e =~ /Unknown slot/;
            return _err( 400, 'not_started',  $e)   if $e =~ /Not started/;
            return _err( 500, 'log_failed',   $e )  if $e =~ /Could not log/;
            return _err( 400, 'bad_request',  $e );
        }
        ( $already, $id ) = ( $res->{already} ? 1 : 0, $res->{id} );
    }

    my $card = $class->_card( $c, $date, $key );
    $st = $ML->slot_state( $c, $key, $date );
    my $slot = $card ? Comserv::Util::HealthKitchen::AppDashboard->slot_json($card)
             : $st   ? { map { $_ => $st->{$_} } qw(key kind label started done duration) }
             :         undef;
    return { status => 200, body => {
        ok => 1, success => 1, verb => $verb, already => $already, date => $date,
        sitename => Comserv::Util::HealthKitchen::IntakeSite->current($c),
        ( $id ? ( id => $id + 0 ) : () ),
        ( $verb eq 'done'
            ? ( consumed => ( $already ? 0 : ( @$deducted ? 1 : 0 ) ),
                deducted => $deducted, skipped => $skipped )
            : () ),
        slot => $slot,
    } };
}

1;
