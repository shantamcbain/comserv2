use strict;
use warnings;
use Test::More;
use lib 'lib';
use Comserv::Util::HealthKitchen;
use Comserv::Util::HealthKitchen::AgePlan;
use Comserv::Util::HealthKitchen::WeekPlan;

my $W = 'Comserv::Util::HealthKitchen::WeekPlan';

is( Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( 1977, 2026 ), 'under50', '49 is under 50' );
is( Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( 1976, 2026 ), '50_64',   '50 starts the middle band' );
is( Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( 1962, 2026 ), '50_64',   '64 stays in the middle band' );
is( Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( 1961, 2026 ), '65plus',  '65 starts the older band' );
is( Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( 1955, 2026 ), '65plus',  'known chart year is 65plus in 2026' );
ok( !defined Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( undef, 2026 ), 'missing year has no band' );
ok( !defined Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( '',    2026 ), 'blank year has no band' );
ok( !defined Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( '55',  2026 ), 'two-digit year has no band' );
ok( !defined Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( 2027,  2026 ), 'future year has no band' );
ok( !defined Comserv::Util::HealthKitchen::AgePlan::age_band_from_year( 1800,  2026 ), 'absurd year has no band' );

ok( Comserv::Util::HealthKitchen::AgePlan::age_aware(undef), 'missing flag is on' );
ok( Comserv::Util::HealthKitchen::AgePlan::age_aware(''),    'blank flag is on' );
ok( !Comserv::Util::HealthKitchen::AgePlan::age_aware(0),    'explicit 0 is off' );
ok( !Comserv::Util::HealthKitchen::AgePlan::age_aware('off'), 'explicit off is off' );
ok( !Comserv::Util::HealthKitchen::AgePlan::age_aware('false'), 'explicit false is off' );

my $chart = {
    birth_year     => '1955',
    sex            => 'woman',
    height_cm      => '171',
    weight_kg      => '82.5',
    activity_level => 'low',
    mobility_notes => 'UNIQUE_MOBILITY_TOKEN',
    week_goal      => 'fat loss',
    allergies      => 'peanut',
};
my $bias = Comserv::Util::HealthKitchen::AgePlan::plan_bias( $chart, 2026 );
is( $bias->{age_band}, '65plus', 'older band from a mocked chart' );
ok( $bias->{protein_forward}, 'older band prefers protein-forward breakfasts' );
ok( $bias->{defer_fast_carb_breakfast}, 'fat-loss goal defers fast-carb fruit' );
is( $bias->{notice}, '', 'a known year has no missing-year notice' );
unlike( $bias->{week_goal}, qr/1955|171|82\.5/, 'goal passed on has no measures' );
is( Comserv::Util::HealthKitchen::AgePlan::goal_for_model('fat loss'), 'fat loss', 'plain goal still passes' );
is( Comserv::Util::HealthKitchen::AgePlan::goal_for_model('fat loss, on metformin 500 mg'), '', 'clinical goal text is not sent to the model' );
is( Comserv::Util::HealthKitchen::AgePlan::goal_for_model('steady energy'), 'steady energy', 'energy goal still passes' );

my $clause = Comserv::Util::HealthKitchen::AgePlan::prompt_clause($bias);
like( $clause, qr/65plus/, 'prompt names the band' );
like( $clause, qr/fat loss/, 'prompt names the goal' );
like( $clause, qr/protein/i, 'prompt asks for protein first' );
unlike( $clause, qr/1955|171|82\.5|UNIQUE_MOBILITY_TOKEN|woman/, 'prompt has no chart values' );
is( Comserv::Util::HealthKitchen::AgePlan::clause_for_chart( $chart, 2026, 0 ), '', 'flag off sends no age clause' );
like( Comserv::Util::HealthKitchen::AgePlan::clause_for_chart( $chart, 2026, undef ), qr/65plus/, 'omitted flag still sends the band' );

my $log = Comserv::Util::HealthKitchen::AgePlan::log_line($bias);
like( $log, qr/band=65plus/, 'log names the band only' );
unlike( $log, qr/1955|171|82\.5|UNIQUE_MOBILITY_TOKEN|woman|fat loss|peanut/, 'log line has no chart values' );
my $leaked = "err 1955 82.5 171 UNIQUE_MOBILITY_TOKEN woman";
my $safe = Comserv::Util::HealthKitchen::AgePlan::redact_for_log( $leaked, $chart );
unlike( $safe, qr/1955|82\.5|171|UNIQUE_MOBILITY_TOKEN|woman/, 'redaction strips chart values from a log' );

my $miss = Comserv::Util::HealthKitchen::AgePlan::plan_bias( { week_goal => 'fat loss', weight_kg => '82.5' }, 2026 );
ok( $miss->{age_neutral}, 'missing year stays age-neutral' );
ok( !$miss->{protein_forward}, 'missing year does not add a protein bias' );
ok( !$miss->{defer_fast_carb_breakfast}, 'missing year does not move berries' );
is( $miss->{notice}, 'Add birth year on the chart to personalise.', 'missing year asks for a birth year' );
unlike( Comserv::Util::HealthKitchen::AgePlan::prompt_clause($miss), qr/82\.5/, 'missing-year prompt still hides weight' );

my $steady = Comserv::Util::HealthKitchen::AgePlan::plan_bias( { birth_year => '1955', week_goal => 'steady energy' }, 2026 );
ok( $steady->{protein_forward}, 'older band still prefers protein without a fat-loss goal' );
ok( !$steady->{defer_fast_carb_breakfast}, 'berries stay unless the goal asks' );

my $young = Comserv::Util::HealthKitchen::AgePlan::plan_bias( { birth_year => '1990', week_goal => 'fat loss' }, 2026 );
ok( !$young->{protein_forward}, 'under 50 is not protein-biased by age' );
ok( !$young->{defer_fast_carb_breakfast}, 'under 50 does not move berries' );

no strict 'refs';
my @R = @{"${W}::RECIPES"};
my ($tmpl) = grep { $_->{code} eq 'HK-WK-OATS' } @R;
my @orig = map { $_->[0] } @{ $tmpl->{ing} };
my ($orig_ri) = grep { $orig[$_] eq 'raspberries' } 0 .. $#orig;
ok( defined $orig_ri, 'oats template leads with other foods before we touch it' );

my $on = Comserv::Util::HealthKitchen::AgePlan::apply_recipe_bias( \@R, $bias, 1 );
my ($oats) = grep { $_->{code} eq 'HK-WK-OATS' } @$on;
my @keys = map { $_->[0] } @{ $oats->{ing} };
isnt( $keys[0], 'raspberries', 'berries are not the first breakfast bite' );
my ($ri) = grep { $keys[$_] eq 'raspberries' } 0 .. $#keys;
my ($yi) = grep { $keys[$_] eq 'yogurt' } 0 .. $#keys;
ok( defined $ri && defined $yi && $ri > $yi, 'berries move after the yogurt' );
like( $oats->{steps}, qr/later/, 'oats steps say berries come later' );

my $off = Comserv::Util::HealthKitchen::AgePlan::apply_recipe_bias( \@R, $bias, 0 );
my ($oats_off) = grep { $_->{code} eq 'HK-WK-OATS' } @$off;
my @kept = map { $_->[0] } @{ $oats_off->{ing} };
is( $kept[$orig_ri], 'raspberries', 'flag off keeps the berry position' );

my $neutral = Comserv::Util::HealthKitchen::AgePlan::apply_recipe_bias( \@R, $miss, 1 );
my ($oats_n) = grep { $_->{code} eq 'HK-WK-OATS' } @$neutral;
my @nk = map { $_->[0] } @{ $oats_n->{ing} };
is( $nk[$orig_ri], 'raspberries', 'missing year does not move berries' );

my @after = map { $_->[0] } @{ $tmpl->{ing} };
is_deeply( \@after, \@orig, 'template list is not mutated' );

my $acts = Comserv::Util::HealthKitchen::AgePlan::activities_for( ['Movement: a walk or a stretch', 'Sleep: keep a regular bedtime'], $bias, 1 );
like( $acts->[0], qr/\AMovement:/, 'activity line stays a movement suggestion' );
unlike( $acts->[0], qr/UNIQUE_MOBILITY_TOKEN|1955|171|82\.5/, 'activity text does not copy chart values' );
is( $acts->[1], 'Sleep: keep a regular bedtime', 'other activities stay' );
my $acts_off = Comserv::Util::HealthKitchen::AgePlan::activities_for( ['Movement: a walk or a stretch'], $bias, 0 );
is( $acts_off->[0], 'Movement: a walk or a stretch', 'flag off leaves the movement line' );

my ($tuna_recipe) = grep { grep { $_->[0] eq 'tuna' } @{ $_->{ing} } } @R;
my $filtered = $W->can('_without_allergens')->( $W->can('_clone_recipes')->(\@R), ['tuna'] );
ok( !( grep { $_->{code} eq $tuna_recipe->{code} } @$filtered ), 'allergen filter drops tuna before bias' );
my $biased = Comserv::Util::HealthKitchen::AgePlan::apply_recipe_bias( $filtered, $bias, 1 );
ok( !( grep { $_->{code} eq $tuna_recipe->{code} } @$biased ), 'bias does not put a filtered recipe back' );

{ package MockCrypto;
  sub encrypt { my ( $cl, $v, $ns ) = @_; die "ns\n" unless $ns eq 'healthkitchen'; return 'ENC:' . reverse $v }
  sub decrypt { my ( $cl, $v ) = @_; $v =~ s/^ENC://; return scalar reverse $v } }
my $hk = Comserv::Util::HealthKitchen->new( crypto => 'MockCrypto' );
my $doc = $hk->chart_document( {
    birth_year => '1955', sex => 'Woman', height_cm => '171', weight_kg => '82.5',
    activity_level => 'Low', mobility_notes => '  stairs  ', week_goal => 'fat loss',
} );
is( $doc->{doc}{sex}, 'woman', 'sex is normalised' );
is( $doc->{doc}{activity_level}, 'low', 'activity is normalised' );
is( $doc->{doc}{height_cm}, '171', 'height stays in the chart document' );
is( $doc->{doc}{weight_kg}, '82.5', 'weight stays in the chart document' );
is( $doc->{doc}{mobility_notes}, 'stairs', 'mobility notes are trimmed' );
ok( $hk->chart_document( { birth_year => '55' } )->{error}, 'bad birth year still rejected' );
ok( $hk->chart_document( { sex => 'other' } )->{error}, 'unknown sex rejected' );
ok( $hk->chart_document( { height_cm => '0' } )->{error}, 'zero height rejected' );
ok( $hk->chart_document( { weight_kg => '-3' } )->{error}, 'negative weight rejected' );
ok( $hk->chart_document( { activity_level => 'athlete' } )->{error}, 'unknown activity rejected' );
my $blank = $hk->chart_document( {} );
ok( $blank->{doc} && !$blank->{error}, 'every new field may be blank' );

my $inputs = $hk->history_matching_inputs( [], {}, $chart );
ok( !( grep { /1955|82\.5|171|UNIQUE_MOBILITY/ } @{ $inputs->{allergens} }, @{ $inputs->{contra_terms} } ),
    'matching inputs ignore year, height, weight and mobility notes' );
is( $inputs->{allergens}[0], 'peanut', 'chart allergies still match' );

my $prompt = $hk->ai_recipe_prompt(
    [ { id => 1, name => 'Oats', qty => 1, unit => 'kg' } ], 1,
    { diet_flags => 'vegetarian', avoid => ['peanut'], age_clause => $clause } );
like( $prompt, qr/65plus/, 'recipe prompt carries the band' );
unlike( $prompt, qr/1955|171|82\.5|UNIQUE_MOBILITY_TOKEN/, 'recipe prompt does not carry chart values' );

# An existing generated recipe is rewritten. A hand recipe with the same code is not.
{
    package HKFakeLineRS;
    sub new { bless { schema => $_[1] }, $_[0] }
    sub create {
        my ( $self, $row ) = @_;
        my $recipe = $self->{schema}{by_id}{ $row->{recipe_id} };
        push @{ $recipe->{line_rows} }, $row if $recipe;
        return 1;
    }
    package HKFakeRecipe;
    sub id          { $_[0]->{id} }
    sub source      { $_[0]->{source} }
    sub recipe_code { $_[0]->{code} }
    sub update      { $_[0]->{saved} = $_[1]; 1 }
    sub lines       { return HKFakeRel->new( $_[0] ) }
    package HKFakeRel;
    sub new    { bless { recipe => $_[1] }, $_[0] }
    sub delete { @{ $_[0]->{recipe}{line_rows} } = (); 1 }
    package HKFakeHit;
    sub new   { bless { schema => $_[1], cond => $_[2] }, $_[0] }
    sub all   { return () }
    sub first {
        my ($self) = @_;
        my $cond = $self->{cond} || {};
        return undef if ( $cond->{name} || '' ) eq 'Morning beverage';
        return $self->{schema}{by_code}{ $cond->{recipe_code} } if $cond->{recipe_code};
        return undef;
    }
    package HKFakeRS;
    sub new    { bless { schema => $_[1], name => $_[2] }, $_[0] }
    sub search { return HKFakeHit->new( $_[0]->{schema}, $_[1] ) }
    sub create {
        my ( $self, $row ) = @_;
        $self->{schema}{created}++;
        my $r = bless { id => ++$self->{schema}{seq}, source => $row->{source}, line_rows => [] }, 'HKFakeRecipe';
        $self->{schema}{by_id}{ $r->{id} } = $r;
        return $r;
    }
    package HKFakeSchema;
    sub txn_do { $_[1]->() }
    sub resultset {
        my ( $self, $name ) = @_;
        return HKFakeLineRS->new($self) if $name eq 'RecipeLine';
        return HKFakeRS->new( $self, $name );
    }
}

my $owned = bless {
    id => 42, source => 'healthkitchen_week_plan', code => 'HK-WK-OATS',
    line_rows => [ { name_raw => 'Frozen raspberries' }, { name_raw => 'Plain yogurt' } ],
}, 'HKFakeRecipe';
my $schema = bless { by_code => { 'HK-WK-OATS' => $owned }, by_id => { 42 => $owned }, seq => 50, created => 0 }, 'HKFakeSchema';
my $refreshed = Comserv::Util::HealthKitchen::WeekPlan::build_week(
    $schema, site => 'test', age_aware => 1, bias => $bias, username => 'test' );
is( $refreshed->{recipes_updated}, 1, 'existing generated recipe is refreshed' );
my @rewritten = map { $_->{name_raw} } @{ $owned->{line_rows} };
is( $rewritten[-1], 'Frozen raspberries', 'saved oats lines move berries last' );
my ($saved_yi) = grep { $rewritten[$_] eq 'Plain yogurt' } 0 .. $#rewritten;
my ($saved_bi) = grep { $rewritten[$_] eq 'Frozen raspberries' } 0 .. $#rewritten;
cmp_ok( $saved_yi, '<', $saved_bi, 'saved yogurt stays before berries' );
like( $owned->{saved}{instructions}, qr/later/, 'saved steps say berries come later' );

my $hand = bless {
    id => 7, source => 'hand', code => 'HK-WK-OATS',
    line_rows => [ { name_raw => 'Frozen raspberries' } ],
}, 'HKFakeRecipe';
my $left = bless { by_code => { 'HK-WK-OATS' => $hand }, by_id => { 7 => $hand }, seq => 1, created => 0 }, 'HKFakeSchema';
my $skipped = Comserv::Util::HealthKitchen::WeekPlan::build_week(
    $left, site => 'test', age_aware => 1, bias => $bias, username => 'test' );
is( $skipped->{recipes_updated}, 0, 'a hand recipe is not rewritten' );
is( $hand->{line_rows}[0]{name_raw}, 'Frozen raspberries', 'hand recipe lines stay' );

done_testing;
