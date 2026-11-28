package Comserv::Util::HealthKitchen::MealSlots;

# READ-ONLY. Builds a user's day of meal/drink slots from:
#   per-user slot times (user pref healthkitchen.meal_slots, keyed by site),
#   drink default recipes (by name), meal plan entries (owner + site),
#   and that day's IntakeLog rows (timing / done / coffee count).
# Every lookup is scoped to the session user + site. Nothing here writes.

use strict;
use warnings;
use Comserv::Util::HealthKitchen::SlotRecipe;

our $PREF_KEY = 'healthkitchen.meal_slots';
my $SR = 'Comserv::Util::HealthKitchen::SlotRecipe';

# Shanta's schedule doubles as the default for a user with no settings.
our @DEFAULT_SLOTS = (
    { key => 'morning_beverage', kind => 'drink', label => 'Morning beverage', start => '05:00', end => '06:00', recipe_name => 'Morning beverage' },
    { key => 'coffee_1',  kind => 'drink', label => 'Coffee',    start => '06:00', end => '06:15', recipe_name => 'Coffee' },
    { key => 'coffee_2',  kind => 'drink', label => 'Coffee',    start => '06:15', end => '06:30', recipe_name => 'Coffee' },
    { key => 'breakfast', kind => 'meal',  label => 'Breakfast', start => '10:00', end => '10:30', plan_slots => ['breakfast'] },
    { key => 'supper',    kind => 'meal',  label => 'Supper',    start => '16:00', end => '17:00', plan_slots => ['dinner'] },
);
our %PLAN_SLOTS = map { $_ => 1 } qw(breakfast lunch dinner snack);

sub _hm_ok { defined $_[0] && $_[0] =~ /\A([01]\d|2[0-3]):[0-5]\d\z/ }
sub hm_to_min { my ( $h, $m ) = split /:/, $_[1]; return $h * 60 + $m }
sub min_to_hm { sprintf '%02d:%02d', int( $_[1] / 60 ) % 24, $_[1] % 60 }

# Validates one site's slot list. Returns cleaned arrayref or undef.
sub clean_slots {
    my ( $class, $list ) = @_;
    return undef unless ref $list eq 'ARRAY' && @$list && @$list <= 20;
    my ( @out, %seen );
    for my $s (@$list) {
        return undef unless ref $s eq 'HASH';
        my $key = $s->{key} // '';
        return undef unless $key =~ /\A[a-z][a-z0-9_]{0,31}\z/ && !$seen{$key}++;
        return undef unless ( $s->{kind} // '' ) =~ /\A(meal|drink)\z/;
        return undef unless _hm_ok( $s->{start} ) && _hm_ok( $s->{end} )
            && $class->hm_to_min( $s->{end} ) > $class->hm_to_min( $s->{start} );
        my $label = $s->{label} // '';
        return undef unless $label =~ /\A[^<>\x00-\x1f]{1,60}\z/;
        my %c = ( key => $key, kind => $s->{kind}, label => $label, start => $s->{start}, end => $s->{end} );
        if ( defined $s->{recipe_name} && length $s->{recipe_name} ) {
            return undef unless $s->{recipe_name} =~ /\A[^<>\x00-\x1f]{1,120}\z/;
            $c{recipe_name} = $s->{recipe_name};
        }
        if ( $s->{plan_slots} ) {
            return undef unless ref $s->{plan_slots} eq 'ARRAY'
                && !grep { !$PLAN_SLOTS{ $_ // '' } } @{ $s->{plan_slots} };
            $c{plan_slots} = [ @{ $s->{plan_slots} } ];
        }
        push @out, \%c;
    }
    return [ sort { $a->{start} cmp $b->{start} } @out ];
}

# Whole pref value: { sitename => [slots] }.
sub valid_pref {
    my ( $class, $v ) = @_;
    return 0 unless ref $v eq 'HASH' && keys %$v <= 50;
    for my $site ( keys %$v ) {
        return 0 unless $site =~ /\A[A-Za-z0-9_.\- ]{1,64}\z/ && $class->clean_slots( $v->{$site} );
    }
    return 1;
}

sub owner {
    my ( $class, $c ) = @_;
    return { user_id => $c->session->{user_id}, username => $c->session->{username},
             sitename => ( $c->stash->{SiteName} || $c->session->{SiteName} ) };
}

sub slots_for {
    my ( $class, $c ) = @_;
    my $o = $class->owner($c);
    my $pref = eval {
        require Comserv::Util::UserPreferences;
        Comserv::Util::UserPreferences->new->get( $c, $o->{user_id}, $PREF_KEY );
    };
    my $mine = ref $pref eq 'HASH' && $o->{sitename} ? $class->clean_slots( $pref->{ $o->{sitename} } ) : undef;
    return $mine || [ map { +{%$_} } @DEFAULT_SLOTS ];
}

sub _recipe_by_name {
    my ( $class, $schema, $name, $owner ) = @_;
    return undef unless $name && $SR->_owner_ok($owner);
    my $r = eval {
        $schema->resultset('Recipe')->search(
            { 'me.name' => $name, 'me.sitename' => $owner->{sitename}, 'me.username_of_poster' => $owner->{username} },
            { order_by => 'me.id', rows => 1 } )->first;
    };
    return $r ? $SR->recipe_card( $schema, $r->id, $owner ) : undef;
}

sub _plan_entries {
    my ( $class, $schema, $owner, $date, $slots ) = @_;
    return () unless $owner->{user_id} && @$slots;
    return eval {
        $schema->resultset('HealthKitchen::MealPlanEntry')->search(
            {   'me.plan_date' => $date, 'me.meal_slot' => { -in => $slots },
                'meal_plan.user_id' => $owner->{user_id}, 'meal_plan.sitename' => $owner->{sitename},
                'meal_plan.status' => { '!=' => 'archived' } },
            { join => 'meal_plan', order_by => [ { -desc => 'meal_plan.id' }, 'me.id' ] } )->all;
    };
}

# Intake rows for the day; [] when the timing columns are not applied yet.
sub _logs {
    my ( $class, $schema, $owner, $from, $to, $opt ) = @_;
    $opt ||= {};
    my %q = (
        user_id  => $owner->{user_id},
        log_date => { -between => [ $from, $to ] },
        kind     => { '!=' => undef },
    );
    $q{sitename} = $owner->{sitename} unless $opt->{any_site};
    my @rows = eval {
        $schema->resultset('HealthKitchen::IntakeLog')->search(
            \%q, { order_by => 'id' } )->all;
    };
    return ( $@ ? 0 : 1, \@rows );
}

# Recurring My day / calendar blocks (todos 2638-2642, comments hk_day_slot:).
our @HK_DAY_SLOTS = qw(first_drink breakfast plate_1000 plate_1700 happy_hour);
sub is_hk_day_slot {
    my ( $class, $key ) = @_;
    return ( $key && $key =~ /\A(?:first_drink|breakfast|plate_1000|plate_1700|happy_hour)\z/ ) ? 1 : 0;
}

sub _hm {
    my ($v) = @_;
    return undef unless defined $v && $v ne '';
    $v = "$v";
    return $1 if $v =~ /[ T](\d{2}:\d{2})/;
    return $1 if $v =~ /\A(\d{2}:\d{2})/;
    return undef;
}

# Same open / done rules as day(), keyed by slot_key for My day check-off.
# { by_site => { sitename => { slot => state } }, by_slot => { slot => state } }
# state: started, ended, done, duration, timing_ready.
# any_site => 1 includes IntakeLog rows for every sitename (My day is all-sites).
sub intake_state {
    my ( $class, $schema, $owner, $date, $opt ) = @_;
    $opt ||= {};
    return { by_site => {}, by_slot => {} }
        unless $schema && $owner && $owner->{user_id} && $date;
    my ( $ready, $logs ) = $class->_logs( $schema, $owner, $date, $date, $opt );
    my %rows_by;
    for my $r ( @{ $logs || [] } ) {
        my $k = $r->slot_key // next;
        next unless $class->is_hk_day_slot($k) || $k =~ /\A[a-z][a-z0-9_]{0,31}\z/;
        my $site = $r->sitename // '';
        push @{ $rows_by{$site}{$k} }, $r;
        push @{ $rows_by{_any}{$k} }, $r;
    }
    my $from = sub {
        my ($rows) = @_;
        my ($open) = grep { $_->started_at && !$_->ended_at } reverse @$rows;
        my ($done) = grep { $_->ended_at } reverse @$rows;
        my $started = $open ? _hm( $open->started_at ) : undef;
        my $ended;
        if ($done) {
            $started = $started // _hm( $done->started_at );
            $ended   = _hm( $done->ended_at );
        }
        return {
            started       => $started,
            ended         => $ended,
            done          => $done ? 1 : 0,
            duration      => $done ? $done->duration_min : undef,
            timing_ready  => $ready ? 1 : 0,
        };
    };
    my %by_site;
    for my $site ( keys %rows_by ) {
        next if $site eq '_any';
        $by_site{$site}{$_} = $from->( $rows_by{$site}{$_} ) for keys %{ $rows_by{$site} };
    }
    my %by_slot;
    $by_slot{$_} = $from->( $rows_by{_any}{$_} ) for keys %{ $rows_by{_any} || {} };
    return { by_site => \%by_site, by_slot => \%by_slot };
}

sub day {
    my ( $class, $c, $date ) = @_;
    my $schema = $c->model('DBEncy');
    my $owner  = $class->owner($c);
    my ( $timing_ready, $logs ) = $class->_logs( $schema, $owner, $date, $date );
    my ( @cards, %seen_entry );
    my $ncard = 0;
    for my $s ( @{ $class->slots_for($c) } ) {
        my %card = ( %$s, recipes => [], _ord => $ncard++ );
        if ( $s->{kind} eq 'drink' ) {
            my $r = $class->_recipe_by_name( $schema, $s->{recipe_name}, $owner );
            push @{ $card{recipes} }, $r if $r;
        }
        for my $e ( $class->_plan_entries( $schema, $owner, $date, $s->{plan_slots} || [] ) ) {
            next if $seen_entry{ $e->id }++;
            my $plan_id = eval { $e->meal_plan_id };
            $plan_id = undef unless defined $plan_id && $plan_id =~ /^\d+$/;
            $card{plan_id} ||= $plan_id if $plan_id;
            my $plan_url = $plan_id ? "/healthkitchen/mealplan/$plan_id" : '';
            my $r = $SR->recipe_card( $schema, $e->recipe_id, $owner );
            if ($r) {
                $r->{entry_id} = $e->id;
                $r->{plan_url} = $plan_url if $plan_url;
                $r->{entry_notes} = $e->can('notes') ? ( $e->notes // '' ) : '';
                push @{ $card{recipes} }, $r;
            }
            else {
                # Typed meal name, no recipe row. Still the dish the card must show.
                my $custom = eval { $e->custom_name } // '';
                $custom =~ s/^\s+|\s+$//g;
                next unless length $custom && $custom !~ /[<>\x00-\x1f]/;
                push @{ $card{recipes} }, {
                    name        => $custom,
                    ingredients => [],
                    url         => $plan_url,
                    entry_id    => $e->id,
                    custom      => 1,
                };
            }
        }
        my $main = $card{recipes}[0];
        $card{title}    = ( $main && $main->{name} ) ? $main->{name} : $s->{label};
        $card{plan_url} = ( $main && $main->{plan_url} ) ? $main->{plan_url}
            : ( $card{plan_id} ? "/healthkitchen/mealplan/$card{plan_id}" : '' );
        my @mine = grep { ( $_->slot_key // '' ) eq $s->{key} } @$logs;
        my ($open) = grep { $_->started_at && !$_->ended_at } reverse @mine;
        my ($done) = grep { $_->ended_at } reverse @mine;
        $card{open_id}  = $open ? $open->id : undef;
        $card{started}  = $open ? substr( "" . $open->started_at, 11, 5 ) : undef;
        $card{done}     = $done ? 1 : 0;
        $card{duration} = $done ? $done->duration_min : undef;
        push @cards, \%card;
    }
    $class->_attach_prep( $schema, $owner, $date, \@cards, $logs );
    @cards = sort { $a->{start} cmp $b->{start} || ( $a->{_ord} // 0 ) <=> ( $b->{_ord} // 0 ) } @cards;
    delete $_->{_ord} for @cards;
    my @out_drinks = grep { ( $_->source // '' ) eq 'drink_out' } @$logs;
    my @meals_out  = grep { ( $_->source // '' ) eq 'meal_out' } @$logs;
    my $coffees = grep { ( $_->kind // '' ) eq 'drink' && ( $_->food_name // '' ) =~ /coffee/i
                         && ( ( $_->source // '' ) eq 'drink_out' || $_->ended_at ) } @$logs;
    require Comserv::Util::HealthKitchen::PrepSchedule;
    my $PS = 'Comserv::Util::HealthKitchen::PrepSchedule';
    return {
        date => $date, prev => $PS->shift_date( $date, -1 ), next => $PS->shift_date( $date, 1 ),
        slots => \@cards, timing_ready => $timing_ready,
        coffees => $coffees,
        drinks_out => [ map { +{ id => $_->id, name => $_->food_name, location => $_->location } } @out_drinks ],
        meals_out  => [ map { +{ id => $_->id, description => $_->description, location => $_->location } } @meals_out ],
    };
}

# Derived make-records. Read-only: an existing plan shows the previous evening
# from recipe text; build_week is what writes the prep row.
sub _attach_prep {
    my ( $class, $schema, $owner, $date, $cards, $logs ) = @_;
    return unless defined $date && $date =~ /\A\d{4}-\d{2}-\d{2}\z/;
    require Comserv::Util::HealthKitchen::PrepSchedule;
    my $PS = 'Comserv::Util::HealthKitchen::PrepSchedule';
    my $tomorrow = $PS->shift_date( $date, 1 ) or return;
    my %job;
    my $queue = sub {
        my ( $r, $place, $eat_date, $entry_id ) = @_;
        return unless $r && $r->{id} && $place && $place->{date} && $eat_date;
        return unless $place->{date} eq $date;
        my $k = $r->{id} . ':' . $eat_date;
        my %copy = %$r;
        delete @copy{qw(eat_only prep_note prep_url entry_notes)};
        $job{$k} ||= { recipe => \%copy, place => $place, eat_date => $eat_date };
        $job{$k}{entry_id} ||= $entry_id if $entry_id;
    };
    my $consider = sub {
        my ( $r, $eat_date, $start, $entry_id, $notes ) = @_;
        return if ( $notes // '' ) eq 'leftovers' || ( $notes // '' ) =~ /\Ahk_prep_for:/;
        my $spec = $PS->spec_from_text( join ' ', grep { defined && length } $r->{name}, $r->{description}, $r->{instructions} );
        return unless $spec;
        my $place = $PS->place( $spec, $eat_date, $start ) or return;
        $r->{prep_note} = $place->{note};
        $r->{prep_url}  = '/healthkitchen?date=' . $place->{date};
        $r->{eat_only}  = 1;
        $queue->( $r, $place, $eat_date, $entry_id );
    };
    for my $card (@$cards) {
        for my $r ( @{ $card->{recipes} || [] } ) {
            $consider->( $r, $date, $card->{start}, $r->{entry_id}, $r->{entry_notes} );
        }
    }
    my $window = sub {
        my ($slot) = @_;
        for my $s (@$cards) {
            next unless ref $s->{plan_slots} eq 'ARRAY' && grep { $_ eq $slot } @{ $s->{plan_slots} };
            return $s->{start} if $s->{start};
        }
        return '10:00' if $slot eq 'breakfast';
        return '16:00' if $slot eq 'dinner';
        return '12:00';
    };
    for my $e ( $class->_plan_entries( $schema, $owner, $tomorrow, [qw(breakfast lunch dinner snack)] ) ) {
        my $notes = $e->can('notes') ? ( $e->notes // '' ) : '';
        my $r = $SR->recipe_card( $schema, $e->recipe_id, $owner ) or next;
        $r->{plan_url} = '/healthkitchen/mealplan/' . $e->meal_plan_id if $e->can('meal_plan_id') && $e->meal_plan_id;
        my $slot = $e->can('meal_slot') ? ( $e->meal_slot // '' ) : '';
        $consider->( $r, $tomorrow, $window->($slot), ( $e->can('id') ? $e->id : undef ), $notes );
    }
    for my $e ( $class->_plan_entries( $schema, $owner, $date, ['prep'] ) ) {
        my $notes = $e->can('notes') ? ( $e->notes // '' ) : '';
        next unless $notes =~ /hk_prep_for:(\d{4}-\d{2}-\d{2}):([a-z]+)/;
        my ( $eat_date, $start ) = ( $1, '21:00' );
        $start = $1 if $notes =~ /start=(\d{2}:\d{2})/;
        my $r = $SR->recipe_card( $schema, $e->recipe_id, $owner );
        $r ||= { id => $e->recipe_id, name => ( $e->can('custom_name') ? ( $e->custom_name // 'Prep' ) : 'Prep' ), ingredients => [], url => '' };
        my ($end) = $PS->add_hm( $start, 20 );
        $queue->( $r, { date => $date, start => $start, end => $end, note => '' }, $eat_date, $e->id );
    }
    my $ord = 1000;
    for my $j ( values %job ) {
        my $rid = $j->{recipe}{id};
        my $yd  = $j->{eat_date};
        $yd =~ s/-//g;
        my $key = "prep_${rid}_$yd";
        $key = substr( $key, 0, 32 );
        my @mine = grep { ( $_->slot_key // '' ) eq $key } @$logs;
        my ($open) = grep { $_->started_at && !$_->ended_at } reverse @mine;
        my ($done) = grep { $_->ended_at } reverse @mine;
        my $name = $j->{recipe}{name} || 'meal';
        push @$cards, {
            key => $key, kind => 'prep', label => 'Prep', _ord => $ord++,
            start => $j->{place}{start}, end => $j->{place}{end},
            title => "Prep: $name", recipes => [ $j->{recipe} ],
            plan_url => $j->{recipe}{plan_url} || '',
            open_id => ( $open ? $open->id : undef ),
            started => ( $open ? substr( '' . $open->started_at, 11, 5 ) : undef ),
            done => ( $done ? 1 : 0 ),
            duration => ( $done ? $done->duration_min : undef ),
        };
        $cards->[-1]{recipes}[0]{entry_id} = $j->{entry_id} if $j->{entry_id};
    }
    return;
}

# Median actual start over the last 14 days; suggest when >= 15 min off and n >= 3.
sub median { my @v = sort { $a <=> $b } @_[ 1 .. $#_ ]; return undef unless @v; my $m = int( @v / 2 ); @v % 2 ? $v[$m] : int( ( $v[ $m - 1 ] + $v[$m] ) / 2 ) }

sub suggest_from_starts {
    my ( $class, $slots, $starts ) = @_;    # $starts = { key => [ 'HH:MM', ... ] }
    my @out;
    for my $s (@$slots) {
        my @m = map { $class->hm_to_min($_) } grep { _hm_ok($_) } @{ $starts->{ $s->{key} } || [] };
        next unless @m >= 3;
        my $med = $class->median(@m);
        my $cur = $class->hm_to_min( $s->{start} );
        next unless abs( $med - $cur ) >= 15;
        push @out, { key => $s->{key}, label => $s->{label}, from => $s->{start}, to => $class->min_to_hm($med), n => scalar @m };
    }
    return \@out;
}

sub suggestions {
    my ( $class, $c, $today ) = @_;
    require Comserv::Util::AppTime;
    my $from = eval { Comserv::Util::AppTime->ymd_plus_days_for( $c, -14 ) } || $today;
    my ( $ok, $logs ) = $class->_logs( $c->model('DBEncy'), $class->owner($c), $from, $today );
    return [] unless $ok;
    my %starts;
    for my $r (@$logs) {
        next unless $r->slot_key && $r->started_at && ( $r->source // '' ) eq 'slot';
        push @{ $starts{ $r->slot_key } }, substr( "" . $r->started_at, 11, 5 );
    }
    return $class->suggest_from_starts( $class->slots_for($c), \%starts );
}

1;
