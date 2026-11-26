package Comserv::Util::HealthKitchen::AgePlan;
use strict;
use warnings;

# Fail-closed age bias for Health Kitchen suggestions.
# Pure functions only. Never log, return, or interpolate a raw birth year,
# height, weight, sex, mobility note, or other chart value into a log line.
# Callers that must write a log use log_line() or redact_for_log().

our @SEX      = qw(woman man prefer_not self_describe);
our @ACTIVITY = qw(low moderate high);

my @PROTEIN_FAT = qw(chia pumpkin_seed hemp yogurt eggs walnut olive_oil avocado tuna sardines cheese beef);
my @FAST_FRUIT  = qw(raspberries berries banana apple grape grapes);
my %PROTEIN_FAT = map { $_ => 1 } @PROTEIN_FAT;
my %FAST_FRUIT  = map { $_ => 1 } @FAST_FRUIT;

# Missing or unrecognised flag stays on. Only an explicit off turns it off.
sub age_aware {
    my ($flag) = @_;
    return 1 if !defined $flag || $flag eq '';
    return 0 if !ref $flag && $flag =~ /\A(?:0|off|false|no)\z/i;
    return 1;
}

# under50 | 50_64 | 65plus | undef. Undef on a missing, future, or absurd year.
sub age_band_from_year {
    my ( $year, $this_year ) = @_;
    return undef unless defined $year && defined $this_year;
    return undef unless $year =~ /\A(?:19|20)\d{2}\z/ && $this_year =~ /\A(?:19|20)\d{2}\z/;
    my $age = $this_year - $year;
    return undef if $age < 0 || $age > 120;
    return 'under50' if $age < 50;
    return '50_64'   if $age < 65;
    return '65plus';
}

sub goal_is_fat_or_metabolic {
    my ($goal) = @_;
    return 0 unless defined $goal && !ref $goal;
    return $goal =~ /fat[\s-]*loss|lose[\s-]*fat|metabolic/i ? 1 : 0;
}

# Strip years and unit-bearing measures before a goal string may leave the process.
sub goal_for_model {
    my ($goal) = @_;
    return '' unless defined $goal && !ref $goal;
    $goal =~ s/[\x00-\x1f]//g;
    $goal =~ s/\b(?:19|20)\d{2}\b/[year]/g;
    $goal =~ s/\b\d+(?:\.\d+)?\s*(?:cm|kg|lb|lbs|pounds)\b//gi;
    $goal =~ s/^\s+|\s+$//g;
    $goal =~ s/\s{2,}/ /g;
    return '' if $goal =~ /diagnos|medicat|prescri|\binsulin\b|\bmetformin\b|\bmg\b|\bcondition\b|\bdisease\b|\bsymptom\b|\bdose\b/i;
    return substr( $goal, 0, 200 );
}

sub _mobility_limits {
    my ($notes) = @_;
    return 0 unless defined $notes && !ref $notes && $notes =~ /\S/;
    return 1;
}

# Fixed templates only. Mobility notes choose the softer line; they are not copied.
sub activity_suggestion {
    my ($chart) = @_;
    $chart = {} unless ref $chart eq 'HASH';
    my $level = lc( $chart->{activity_level} // '' );
    $level = '' unless $level =~ /\A(?:low|moderate|high)\z/;
    if ( _mobility_limits( $chart->{mobility_notes} ) ) {
        return 'Movement: rest, or seated strength if it feels comfortable. Not a medical order.';
    }
    return 'Movement: rest, or a short easy walk if it feels alright. Not a medical order.'
        if $level eq 'low';
    return 'Movement: strength work and a walk, and rest when you need it. Not a medical order.'
        if $level eq 'high';
    return 'Movement: a walk, with a little strength if you want it. Not a medical order.'
        if $level eq 'moderate';
    return 'Movement: a walk, some strength, or rest - pick what fits today. Not a medical order.';
}

# Informational bias. Does not include birth year, height, weight, sex, or mobility notes.
sub plan_bias {
    my ( $chart, $this_year ) = @_;
    $chart = {} unless ref $chart eq 'HASH';
    my $band  = age_band_from_year( $chart->{birth_year}, $this_year );
    my $older = ( $band && $band ne 'under50' ) ? 1 : 0;
    my $defer = ( $older && goal_is_fat_or_metabolic( $chart->{week_goal} ) ) ? 1 : 0;
    return {
        age_band                   => $band,
        age_neutral                => $band ? 0 : 1,
        notice                     => $band ? '' : 'Add birth year on the chart to personalise.',
        protein_forward            => $older ? 1 : 0,
        defer_fast_carb_breakfast  => $defer,
        week_goal                  => goal_for_model( $chart->{week_goal} ),
        activity_suggestion        => activity_suggestion($chart),
        protein_note               => $older
            ? 'Prefer protein-forward breakfasts. Informational only, not a medical claim.'
            : '',
    };
}

sub prompt_clause {
    my ($bias) = @_;
    return '' unless ref $bias eq 'HASH';
    my @bits;
    if ( $bias->{age_band} && $bias->{age_band} =~ /\A(?:under50|50_64|65plus)\z/ ) {
        push @bits, 'Age band: ' . $bias->{age_band} . '.';
    }
    else {
        push @bits, 'Age band: unknown. Stay age-neutral. Do not guess an age.';
    }
    push @bits, $bias->{protein_note} if $bias->{protein_note};
    if ( my $goal = $bias->{week_goal} ) {
        push @bits, 'Week goal: ' . $goal . '.';
    }
    if ( $bias->{defer_fast_carb_breakfast} ) {
        push @bits, 'Do not lead breakfast with fast-carb fruit. Put protein or fat first, and move berries later in the meal.';
    }
    push @bits, 'Do not ask for or repeat a birth year, height, or weight.';
    return join( "\n", @bits ) . "\n";
}

# $flag follows age_aware(): omitted/undef is on.
sub clause_for_chart {
    my ( $chart, $this_year, $flag ) = @_;
    return '' unless age_aware($flag);
    return prompt_clause( plan_bias( $chart, $this_year ) );
}

sub log_line {
    my ($bias) = @_;
    $bias = {} unless ref $bias eq 'HASH';
    my $band = $bias->{age_band} || 'neutral';
    $band = 'neutral' unless $band =~ /\A(?:under50|50_64|65plus)\z/;
    return 'age_bias band=' . $band
        . ' protein=' . ( $bias->{protein_forward} ? 1 : 0 )
        . ' defer_fruit=' . ( $bias->{defer_fast_carb_breakfast} ? 1 : 0 );
}

# Backstop for a log that might have echoed a chart. Never logs the chart itself.
sub redact_for_log {
    my ( $msg, $chart ) = @_;
    $msg = defined $msg ? "$msg" : '';
    return $msg unless ref $chart eq 'HASH';
    my @always  = qw(birth_year height_cm weight_kg mobility_notes);
    my @if_long = qw(sex week_goal activity_level allergies conditions medications avoided_foods);
    my %always  = map { $_ => 1 } @always;
    for my $k ( @always, @if_long ) {
        my $v = $chart->{$k};
        next unless defined $v && !ref $v;
        $v =~ s/^\s+|\s+$//g;
        next if length $v < 2;
        next if length $v < 4 && !$always{$k};
        my $q = quotemeta $v;
        $msg =~ s/$q/[redacted]/g;
    }
    return $msg;
}

sub validate_chart_fields {
    my ($doc) = @_;
    return 'Chart could not be read.' unless ref $doc eq 'HASH';
    my $year = $doc->{birth_year} // '';
    if ( length $year && $year !~ /\A(?:19|20)\d{2}\z/ ) {
        return 'Birth year must be a four-digit year, or left blank.';
    }
    my $sex = lc( $doc->{sex} // '' );
    if ( length $sex && !grep { $_ eq $sex } @SEX ) {
        return 'Sex must be woman, man, prefer not to say, self-describe, or left blank.';
    }
    $doc->{sex} = $sex;
    for my $k (qw(height_cm weight_kg)) {
        my $v = $doc->{$k} // '';
        next unless length $v;
        if ( $v !~ /\A\d{1,3}(?:\.\d{1,2})?\z/ || $v == 0 ) {
            return 'Height and weight must be positive numbers, or left blank.';
        }
        $doc->{$k} = $v;
    }
    my $act = lc( $doc->{activity_level} // '' );
    if ( length $act && !grep { $_ eq $act } @ACTIVITY ) {
        return 'Activity level must be low, moderate, high, or left blank.';
    }
    $doc->{activity_level} = $act;
    my $notes = $doc->{mobility_notes} // '';
    $notes =~ s/<[^>]*>//g;
    $notes =~ s/^\s+|\s+$//g;
    $doc->{mobility_notes} = substr( $notes, 0, 2000 );
    return undef;
}

sub clone_recipes {
    my ($recipes) = @_;
    my @out;
    for my $r ( @{ $recipes || [] } ) {
        next unless ref $r eq 'HASH';
        my %c = %$r;
        $c{ing} = [ map { ref $_ eq 'ARRAY' ? [@$_] : $_ } @{ $r->{ing} || [] } ];
        push @out, \%c;
    }
    return \@out;
}

sub _partition_breakfast {
    my ($ing) = @_;
    my ( @protein, @fruit, @rest );
    for my $i ( @{ $ing || [] } ) {
        next unless ref $i eq 'ARRAY';
        my $k = $i->[0] // '';
        if ( $FAST_FRUIT{$k} )  { push @fruit,   $i }
        elsif ( $PROTEIN_FAT{$k} ) { push @protein, $i }
        else                    { push @rest,    $i }
    }
    return [ @protein, @rest, @fruit ];
}

# $enabled false: same ingredient order (still a copy, so callers cannot mutate templates).
# Berry move only when the bias says so. Breakfast slot only.
sub apply_recipe_bias {
    my ( $recipes, $bias, $enabled ) = @_;
    my $copy = clone_recipes($recipes);
    return $copy unless $enabled;
    return $copy unless ref $bias eq 'HASH' && $bias->{defer_fast_carb_breakfast};
    for my $r (@$copy) {
        next unless ( $r->{slot} || '' ) eq 'breakfast';
        $r->{ing} = _partition_breakfast( $r->{ing} );
        if ( ( $r->{code} || '' ) eq 'HK-WK-OATS' ) {
            $r->{steps} = 'Stir yogurt with chia, pumpkin seeds and hemp first. '
                . 'Mix in oats and cinnamon. Add raspberries later, not as the first bite. Chill overnight.';
        }
    }
    return $copy;
}

# Flag off returns a copy of the list, not the same array, so a caller cannot mutate the template.
sub activities_for {
    my ( $defaults, $bias, $enabled ) = @_;
    my @out = @{ $defaults || [] };
    return \@out unless $enabled && ref $bias eq 'HASH' && $bias->{activity_suggestion};
    return [ map { /\AMovement:/ ? $bias->{activity_suggestion} : $_ } @out ];
}

1;
