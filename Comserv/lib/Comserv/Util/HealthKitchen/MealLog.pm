package Comserv::Util::HealthKitchen::MealLog;

# Writes hk_intake_log rows for meal slots (Start / Stop / Done) and quick
# adds (+ Drink out: count only; + Meal out: described meal). No inventory
# change here: "Mark made" stays /healthkitchen/recipe_make (consume_recipe).
# All rows are the session user's + site. Callers check OriginCheck (POST).

use strict;
use warnings;
use Comserv::Util::HealthKitchen::MealSlots;
use Comserv::Util::HealthKitchen::IntakeSite;
my $MS = 'Comserv::Util::HealthKitchen::MealSlots';

sub _now {
    my ( $class, $c ) = @_;
    require Comserv::Util::AppTime;
    my $dt = Comserv::Util::AppTime->now_user_dt($c);
    return ( $dt->ymd, $dt->ymd . ' ' . $dt->hms );
}

sub _rs { $_[1]->model('DBEncy')->resultset('HealthKitchen::IntakeLog') }

# kind + label of the recurring My day blocks (comments hk_day_slot:<key>).
our %HK_DAY = (
    first_drink => [ 'drink', 'First drink' ], breakfast  => [ 'meal', 'Breakfast' ],
    plate_1000  => [ 'meal',  '10:00 plate' ], plate_1700 => [ 'meal', '17:00 plate' ],
    happy_hour  => [ 'drink', 'Happy hour' ],
);

sub _slot {
    my ( $class, $c, $key ) = @_;
    return undef unless defined $key && $key =~ /\A[a-z][a-z0-9_]{0,31}\z/;
    # Prep cards are derived for the day, not stored in the user's slot list.
    return { key => $key, kind => 'meal', label => 'Prep', start => '21:00', end => '21:20' }
        if $key =~ /\Aprep_[a-z0-9_]+\z/;
    my ($s) = grep { $_->{key} eq $key } @{ $MS->slots_for($c) };
    return $s if $s;
    # My day / calendar blocks (todos 2638-2642, hk_day_slot:) are not in the user's slot list.
    my $d = $HK_DAY{$key} or return undef;
    return { key => $key, kind => $d->[0], label => $d->[1], start => '', end => '' };
}

sub _open_row {
    my ( $class, $c, $o, $date, $key ) = @_;
    return $class->_rs($c)->search(
        { user_id => $o->{user_id}, sitename => $o->{sitename}, log_date => $date,
          slot_key => $key, source => 'slot', ended_at => undef, started_at => { '!=' => undef } },
        { order_by => { -desc => 'id' }, rows => 1 } )->first;
}

sub _minutes {
    my ( $class, $from, $to ) = @_;
    return undef unless ref $from && $from->can('epoch');
    my $f = $from->epoch;
    require DateTime;
    my ( $Y, $M, $D, $h, $m, $s ) = $to =~ /(\d+)-(\d+)-(\d+) (\d+):(\d+):(\d+)/;
    my $t = DateTime->new( year => $Y, month => $M, day => $D, hour => $h, minute => $m, second => $s,
                           time_zone => $from->time_zone );
    my $d = int( ( $t->epoch - $f ) / 60 + 0.5 );
    return $d < 0 ? 0 : $d;
}

# Today's state of one slot (same open / done rules as MealSlots->day):
# { started => 'HH:MM' while a timer is open else undef, done => 0|1, duration, label, kind }.
# Works for any slot key, including My day blocks that have no card in day().
sub slot_state {
    my ( $class, $c, $key, $date ) = @_;
    my $o = $MS->owner($c);
    return undef unless $o->{user_id} && $o->{sitename};
    my @mine = eval {
        $class->_rs($c)->search(
            { user_id => $o->{user_id}, sitename => $o->{sitename}, log_date => $date,
              slot_key => $key, source => 'slot' }, { order_by => 'id' } )->all;
    };
    my ($open) = grep { $_->started_at && !$_->ended_at } reverse @mine;
    my ($done) = grep { $_->ended_at } reverse @mine;
    my $slot = $class->_slot( $c, $key ) || {};
    return {
        key => $key, kind => $slot->{kind}, label => $slot->{label},
        started  => ( $open ? substr( '' . $open->started_at, 11, 5 ) : undef ),
        done     => ( $done ? 1 : 0 ),
        duration => ( $done ? $done->duration_min : undef ),
    };
}

# action: start | stop | done. Returns { ok, error?, id? }.
sub slot_action {
    my ( $class, $c, $action, $key, $args ) = @_;
    # args->{sitename}: the todo's site (validated; falls back to the current site).
    return Comserv::Util::HealthKitchen::IntakeSite->with_site( $c, ( $args || {} )->{sitename},
        sub { $class->_slot_action( $c, $action, $key, $args ) } );
}

sub _slot_action {
    my ( $class, $c, $action, $key, $args ) = @_;
    my $o = $MS->owner($c);
    return { ok => 0, error => 'Please log in.' } unless $o->{user_id} && $o->{sitename};
    return { ok => 0, error => 'Unknown action.' } unless ( $action // '' ) =~ /\A(start|stop|done)\z/;
    my $slot = $class->_slot( $c, $key ) or return { ok => 0, error => 'Unknown slot.' };
    my ( $date, $now ) = $class->_now($c);
    my ( $recipe_id, $entry_id, $name ) = $class->_slot_recipe( $c, $slot, $date, $args );
    my $res = eval {
        my $open = $class->_open_row( $c, $o, $date, $key );
        if ( $action eq 'start' ) {
            return { ok => 1, id => $open->id, already => 1 } if $open;
            my $row = $class->_rs($c)->create( {
                user_id => $o->{user_id}, sitename => $o->{sitename}, log_date => $date,
                meal_slot => ( $slot->{kind} eq 'meal' ? 'meal' : 'drink' ), kind => $slot->{kind},
                slot_key => $key, recipe_id => $recipe_id, meal_plan_entry_id => $entry_id,
                food_name => $name, servings => 1, started_at => $now, source => 'slot' } );
            return { ok => 1, id => $row->id };
        }
        if ($open) {
            $open->update( { ended_at => $now, duration_min => $class->_minutes( $open->started_at, $now ) } );
            return { ok => 1, id => $open->id };
        }
        return { ok => 0, error => 'Not started.' } if $action eq 'stop';
        my $row = $class->_rs($c)->create( {
            user_id => $o->{user_id}, sitename => $o->{sitename}, log_date => $date,
            meal_slot => ( $slot->{kind} eq 'meal' ? 'meal' : 'drink' ), kind => $slot->{kind},
            slot_key => $key, recipe_id => $recipe_id, meal_plan_entry_id => $entry_id,
            food_name => $name, servings => 1, started_at => $now, ended_at => $now,
            duration_min => 0, source => 'slot' } );
        return { ok => 1, id => $row->id };
    };
    return $res if $res;
    return { ok => 0, error => 'Could not log (has Schema Compare added the IntakeLog timing columns?).' };
}

# THE meal writer. One meal event = the intake log row (consumption) and, when
# consume=1, the ingredient deduction (stock), in ONE transaction: either both land
# or neither does. Used by Done on My day / the Health Kitchen page / Android and by
# Chat with AI (typed or spoken). consume=0 is the restaurant case: log only.
# A slot already finished today is not logged or deducted twice (the same rule the
# Done button has always had).
sub log_meal {
    my ( $class, $c, $args ) = @_;
    $args ||= {};
    # Android and the JSON APIs pass an explicit site; honour it for this call only.
    if ( defined $args->{sitename} && length $args->{sitename} ) {
        require Comserv::Util::HealthKitchen::IntakeSite;
        return Comserv::Util::HealthKitchen::IntakeSite->with_site(
            $c, $args->{sitename},
            sub { $class->log_meal( $c, { %$args, sitename => undef } ) } );
    }
    my $o = $MS->owner($c);
    return { ok => 0, error => 'Please log in.' } unless $o->{user_id} && $o->{sitename};

    my $key = $args->{slot} // '';
    return { ok => 0, error => 'Unknown slot.' } unless $key =~ /\A[a-z][a-z0-9_]{0,31}\z/;
    my $slot = $class->_slot( $c, $key ) or return { ok => 0, error => 'Unknown slot.' };

    my $want_consume = $args->{consume} ? 1 : 0;
    my $want_rid     = ( $args->{recipe_id} // '' ) =~ /\A\d+\z/ ? $args->{recipe_id} + 0 : undef;
    my $batches      = $args->{batches};

    my ( $date, $now ) = $class->_now($c);
    # An explicit date is honoured (the JSON API and a back-dated log pass one);
    # anything malformed falls back to today rather than writing a bogus day.
    if ( Comserv::Util::AppTime->is_ymd( $args->{date} ) ) {
        $date = $args->{date};
    }

    # One meal event per slot per day, exactly as the Done button behaves.
    my $st = $class->slot_state( $c, $key, $date );
    if ( $st && $st->{done} && !$st->{started} ) {
        return { ok => 1, already => 1, date => $date,
                 consumed => 0, deducted => [], skipped => [] };
    }

    my ( $recipe_id, $entry_id, $name ) =
        $class->_slot_recipe( $c, $slot, $date, { recipe_id => $want_rid } );
    # A caller-supplied name (meal out, or what the user said to Chat) becomes the
    # food name when the slot has no recipe of its own.
    my $food_name = $name;
    if ( !$recipe_id && defined $args->{food_name} && length $args->{food_name} ) {
        $food_name = substr( $args->{food_name}, 0, 255 );
    }
    my $where = ( defined $args->{location} && length $args->{location} )
        ? substr( $args->{location}, 0, 255 ) : undef;

    my ( $out, $open );
    # A hashref, not undef: _consume_recipe_locked records the failing ingredient in
    # here, and a by-value undef would discard it and report 'database error'.
    my $state = {};
    my $ok = eval {
        $c->model('DBEncy')->txn_do( sub {
            if ( $open = $class->_open_row( $c, $o, $date, $key ) ) {
                # A running timer: close that row, never open a second one.
                $open->update( {
                    ended_at     => $now,
                    duration_min => $class->_minutes( $open->started_at, $now ),
                    ( $recipe_id ? ( recipe_id => $recipe_id ) : () ),
                    ( $where     ? ( location  => $where )     : () ),
                } );
                $out = { id => $open->id + 0 };
            }
            else {
                my $row = $class->_rs($c)->create( {
                    user_id   => $o->{user_id}, sitename => $o->{sitename}, log_date => $date,
                    meal_slot => ( $slot->{kind} eq 'meal' ? 'meal' : 'drink' ),
                    kind      => $slot->{kind}, slot_key => $key,
                    recipe_id => $recipe_id, meal_plan_entry_id => $entry_id,
                    food_name => $food_name, servings => 1,
                    started_at => $now, ended_at => $now, duration_min => 0, source => 'slot',
                    ( $where ? ( location => $where ) : () ),
                } );
                $out = { id => $row->id + 0 };
            }

            my ( @deducted, @skipped );
            if ( $want_consume && $recipe_id ) {
                require Comserv::Util::HealthKitchen;
                my $hk = Comserv::Util::HealthKitchen->new;
                my $b  = $hk->valid_batches( $c, $batches );
                $b = 1 unless defined $b;
                my $res = $hk->_consume_recipe_locked( $c, $recipe_id, $b, $state );
                if ( $res && $res->{ok} ) {
                    @deducted = @{ $res->{deducted} || [] };
                    @skipped  = @{ $res->{skipped}  || [] };
                }
                elsif ( $res && $res->{error} ) {
                    # Recipe unreadable or not found: keep the meal, deduct nothing.
                    push @skipped, { name => $food_name || 'recipe', reason => $res->{error} };
                }
            }
            elsif ( $want_consume ) {
                push @skipped, {
                    name   => $food_name || $slot->{label},
                    reason => 'no recipe for this slot, so nothing was deducted',
                };
            }
            $out->{deducted} = \@deducted;
            $out->{skipped}  = \@skipped;
            $out->{consumed} = ( $want_consume && $recipe_id ) ? 1 : 0;
        } );
        1;
    };
    unless ($ok) {
        my $failed = $state && $state->{failed};
        my $why    = $failed ? "$failed->{name}: $failed->{reason}" : 'database error';
        require Comserv::Util::Logging;
        Comserv::Util::Logging->instance->log_with_details( $c, 'error', __FILE__, __LINE__,
            'log_meal', "slot $key meal rolled back ($why): $@" );
        return { ok => 0, rolled_back => 1, deducted => [],
                 error => "Nothing was recorded: $why" };
    }
    return {
        ok       => 1,
        already  => 0,
        date     => $date,
        ( $out->{id} ? ( id => $out->{id} ) : () ),
        consumed => $out->{consumed} ? 1 : 0,
        deducted => $out->{deducted},
        skipped  => $out->{skipped},
    };
}

# Recipe for the log row: an explicit recipe_id must be one of this slot's
# own (owner+site scoped) cards; otherwise the first card.
sub _slot_recipe {
    my ( $class, $c, $slot, $date, $args ) = @_;
    my $day = $MS->day( $c, $date );
    my ($card) = grep { $_->{key} eq $slot->{key} } @{ $day->{slots} };
    my @r = $card ? @{ $card->{recipes} } : ();
    my $want = ( $args && ( $args->{recipe_id} // '' ) =~ /\A\d+\z/ ) ? $args->{recipe_id} : undef;
    my ($r) = $want ? grep { $_->{id} == $want } @r : @r;
    return ( $r ? ( $r->{id}, $r->{entry_id}, $r->{name} ) : ( undef, undef, $slot->{label} ) );
}

sub _clean_text {
    my ( $class, $v, $max ) = @_;
    $v //= '';
    $v =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
    $v =~ s/^\s+|\s+$//g;
    return length $v ? substr( $v, 0, $max ) : undef;
}

# + Drink out: counts only (coffee at a meeting / coffee shop). No inventory.
sub drink_out {
    my ( $class, $c, $args ) = @_;
    my $o = $MS->owner($c);
    return { ok => 0, error => 'Please log in.' } unless $o->{user_id} && $o->{sitename};
    my $what = $class->_clean_text( $args->{what}, 60 ) // 'Coffee';
    my $where = $class->_clean_text( $args->{location}, 255 );
    my ( $date, $now ) = $class->_now($c);
    my $id = eval {
        $class->_rs($c)->create( {
            user_id => $o->{user_id}, sitename => $o->{sitename}, log_date => $date,
            meal_slot => 'drink', kind => 'drink', food_name => "$what (out)", servings => 1,
            started_at => $now, ended_at => $now, duration_min => 0,
            source => 'drink_out', location => $where } )->id;
    };
    return $id ? { ok => 1, id => $id } : { ok => 0, error => 'Could not log drink.' };
}

# + Meal out: description of what was eaten (typed, dictated or from Chat with AI).
sub meal_out {
    my ( $class, $c, $args ) = @_;
    my $o = $MS->owner($c);
    return { ok => 0, error => 'Please log in.' } unless $o->{user_id} && $o->{sitename};
    my $desc = $class->_clean_text( $args->{description}, 4000 )
        or return { ok => 0, error => 'Describe what you ate.' };
    my $where = $class->_clean_text( $args->{location}, 255 );
    my ( $date, $now ) = $class->_now($c);
    my $name = substr( $desc, 0, 80 );
    my $row = eval {
        $class->_rs($c)->create( {
            user_id => $o->{user_id}, sitename => $o->{sitename}, log_date => $date,
            meal_slot => 'meal', kind => 'meal', food_name => $name, servings => 1,
            started_at => $now, ended_at => $now, duration_min => 0,
            source => 'meal_out', location => $where, description => $desc } );
    };
    return { ok => 0, error => 'Could not log meal.' } unless $row;
    $class->nutrition_estimate_hook( $c, $row );
    return { ok => 1, id => $row->id };
}

# HOOK (later): AI nutrition estimate for a described meal. Should fill the
# IntakeLog nutrient columns (calories, protein_g, ...) for this owner's row.
# Intentionally a no-op now.
sub nutrition_estimate_hook { return undef }

1;
