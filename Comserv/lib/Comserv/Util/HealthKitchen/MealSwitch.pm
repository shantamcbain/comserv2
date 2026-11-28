package Comserv::Util::HealthKitchen::MealSwitch;

# Replace one planned dish, every dish in one meal slot, or the recipe on a
# drink slot. Owner + site only. The replacement must already be on the
# user's allowed recipe list (allergen filter included).

use strict;
use warnings;
use Comserv::Util::Logging;
use Comserv::Util::HealthKitchen;
use Comserv::Util::HealthKitchen::MealSlots;

my $MS = 'Comserv::Util::HealthKitchen::MealSlots';

sub _log {
    my ( $c, $sub, $msg ) = @_;
    Comserv::Util::Logging->instance->log_with_details( $c, 'error', __FILE__, __LINE__, $sub, $msg );
    return;
}

sub _allowed {
    my ( $class, $c, $recipe_id ) = @_;
    return undef unless defined $recipe_id && $recipe_id =~ /\A\d+\z/;
    my $pack = eval { Comserv::Util::HealthKitchen->new->meal_plan_recipes($c) } || {};
    my $ok = $pack->{allowed} || [];
    my ($rec) = grep { defined $_->{id} && $_->{id} =~ /\A\d+\z/ && $_->{id} == $recipe_id } @$ok;
    return $rec;
}

sub apply {
    my ( $class, $c, $args ) = @_;
    $args = {} unless ref $args eq 'HASH';
    my $rec = $class->_allowed( $c, $args->{recipe_id} );
    return { ok => 0, error => 'Pick a recipe from your list.' } unless $rec;
    my $scope = $args->{scope} // '';
    return $class->_part( $c, $args->{entry_id}, $rec )  if $scope eq 'part';
    return $class->_meal( $c, $args, $rec )              if $scope eq 'meal';
    return $class->_drink( $c, $args->{slot}, $rec )     if $scope eq 'drink';
    return { ok => 0, error => 'Unknown switch.' };
}

sub _entry_rs {
    my ( $c, $where ) = @_;
    my $o = $MS->owner($c);
    return $c->model('DBEncy')->resultset('HealthKitchen::MealPlanEntry')->search(
        {   %$where,
            'meal_plan.user_id'  => $o->{user_id},
            'meal_plan.sitename' => $o->{sitename},
            'meal_plan.status'   => { '!=' => 'archived' },
        },
        { join => 'meal_plan', order_by => [ { -desc => 'meal_plan.id' }, 'me.id' ] },
    );
}

sub _drop_prep {
    my ( $c, $plan_id, $date, $slot ) = @_;
    return unless $plan_id && $plan_id =~ /\A\d+\z/;
    return unless $date && $date =~ /\A\d{4}-\d{2}-\d{2}\z/;
    return unless $slot && $slot =~ /\A(?:breakfast|lunch|dinner|snack)\z/;
    my $ok = eval {
        $c->model('DBEncy')->resultset('HealthKitchen::MealPlanEntry')->search( {
            meal_plan_id => $plan_id,
            meal_slot    => 'prep',
            notes        => { like => "hk_prep_for:$date:$slot%" },
        } )->delete;
        1;
    };
    _log( $c, '_drop_prep', "failed: $@" ) unless $ok;
    return;
}

sub _part {
    my ( $class, $c, $entry_id, $rec ) = @_;
    return { ok => 0, error => 'That dish is not on a plan.' }
        unless $entry_id && $entry_id =~ /\A\d+\z/;
    my $e = eval { _entry_rs( $c, { 'me.id' => $entry_id } )->first };
    _log( $c, '_part', "lookup failed: $@" ) if $@;
    return { ok => 0, error => 'That dish is not on your plan.' } unless $e;
    if ( ( $e->meal_slot // '' ) eq 'prep' && ( $e->notes // '' ) =~ /hk_prep_for:(\d{4}-\d{2}-\d{2}):([a-z]+)/ ) {
        my ( $eat_date, $eat_slot ) = ( $1, $2 );
        my $eat = eval {
            _entry_rs( $c, { 'me.meal_plan_id' => $e->meal_plan_id, 'me.plan_date' => $eat_date, 'me.meal_slot' => $eat_slot } )->first;
        };
        $e = $eat if $eat;
    }
    my $plan_id = $e->meal_plan_id;
    my $date    = $e->plan_date ? $e->plan_date . '' : '';
    my $slot    = $e->meal_slot // '';
    my $ok = eval { $e->update( { recipe_id => $rec->{id}, custom_name => undef } ); 1 };
    unless ($ok) {
        _log( $c, '_part', "update failed: $@" );
        return { ok => 0, error => 'Could not switch that dish.' };
    }
    _drop_prep( $c, $plan_id, $date, $slot );
    return { ok => 1 };
}

sub _meal {
    my ( $class, $c, $args, $rec ) = @_;
    my $date = $args->{date} // '';
    my $slot = $args->{plan_slot} // '';
    return { ok => 0, error => 'Pick a day and a meal.' }
        unless $date =~ /\A\d{4}-\d{2}-\d{2}\z/ && $slot =~ /\A(?:breakfast|lunch|dinner|snack)\z/;
    my @rows = eval { _entry_rs( $c, { 'me.plan_date' => $date, 'me.meal_slot' => $slot } )->all };
    _log( $c, '_meal', "lookup failed: $@" ) if $@;
    return { ok => 0, error => 'Nothing planned in that meal to switch.' } unless @rows;
    my $keep = shift @rows;
    my $ok = eval {
        $keep->update( { recipe_id => $rec->{id}, custom_name => undef } );
        $_->delete for @rows;
        1;
    };
    unless ($ok) {
        _log( $c, '_meal', "update failed: $@" );
        return { ok => 0, error => 'Could not switch that meal.' };
    }
    my %plans = map { $_->meal_plan_id => 1 } ( $keep, @rows );
    _drop_prep( $c, $_, $date, $slot ) for keys %plans;
    return { ok => 1 };
}

sub _drink {
    my ( $class, $c, $key, $rec ) = @_;
    return { ok => 0, error => 'That drink slot is not on your schedule.' }
        unless defined $key && $key =~ /\A[a-z][a-z0-9_]{0,31}\z/;
    my $name = $rec->{name} // '';
    return { ok => 0, error => 'That recipe name cannot be used on a drink slot.' }
        unless $name =~ /\A[^<>\x00-\x1f]{1,120}\z/;
    my $slots = $MS->slots_for($c);
    my $found;
    for my $s (@$slots) {
        next unless $s->{key} eq $key && ( $s->{kind} // '' ) eq 'drink';
        $s->{recipe_name} = $name;
        $found = 1;
    }
    return { ok => 0, error => 'That drink slot is not on your schedule.' } unless $found;
    my $clean = $MS->clean_slots($slots) or return { ok => 0, error => 'Could not save that switch.' };
    my $o = $MS->owner($c);
    require Comserv::Util::UserPreferences;
    my $up  = Comserv::Util::UserPreferences->new;
    my $all = eval { $up->get( $c, $o->{user_id}, $Comserv::Util::HealthKitchen::MealSlots::PREF_KEY ) };
    if ($@) {
        _log( $c, '_drink', "read failed: $@" );
        return { ok => 0, error => 'Could not read meal times.' };
    }
    $all = {} unless ref $all eq 'HASH';
    $all->{ $o->{sitename} } = $clean;
    my $res = eval { $up->set_many( $c, $o->{user_id}, { $Comserv::Util::HealthKitchen::MealSlots::PREF_KEY => $all } ) };
    _log( $c, '_drink', "save failed: $@" ) if $@ || !$res;
    return $res && $res->{ok} ? { ok => 1 } : { ok => 0, error => ( $res && $res->{error} ) || 'Could not save that switch.' };
}

1;
