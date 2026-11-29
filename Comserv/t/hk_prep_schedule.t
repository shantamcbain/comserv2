use strict;
use warnings;
use lib 'lib', 't/lib';
use Test::More;
use Comserv::Util::HealthKitchen::PrepSchedule;
use Comserv::Util::HealthKitchen::WeekPlan;

my $PS = 'Comserv::Util::HealthKitchen::PrepSchedule';

my $oats = $PS->spec_from_text('Mix; chill overnight. Make the night before.');
is $oats->{kind}, 'overnight', 'overnight phrase is a previous-evening prep';

my $placed = $PS->place( $oats, '2026-11-27', '10:00' );
is $placed->{date},  '2026-11-26', 'day 1 eat date puts the make-record on the previous evening';
is $placed->{start}, '21:00',      'previous evening is 21:00';
like $placed->{note}, qr/2026-11-26 21:00/, 'eat slot is told where the record is';
is $PS->shift_date( '2026-03-01', -1 ), '2026-02-28', 'month boundary, non-leap';
is $PS->shift_date( '2024-03-01', -1 ), '2024-02-29', 'leap day';

my $las = $PS->spec_from_text('bake covered 45 min at 375 F, uncover 10 min');
is $las->{minutes}, 55, 'cook minutes sum';
my $lead = $PS->place( $las, '2026-11-27', '16:00' );
is $lead->{date},  '2026-11-27', 'same-day lead stays on the eat date';
is $lead->{start}, '15:05',      '55 min before supper';
is $lead->{end},   '16:00',      'prep ends when the eat slot starts';

ok !$PS->spec_from_text('Soften onion and mushrooms, add eggs.'), 'no clock time stays in the slot';
ok !$PS->spec_from_text('simmer 10 min'), 'under 15 min stays in the slot';

my $cross = $PS->place( { kind => 'lead', minutes => 30 }, '2026-11-27', '00:10' );
is $cross->{date},  '2026-11-26', 'lead that crosses midnight is the previous day';
is $cross->{start}, '23:40',      '30 min before 00:10';

my ($oat_t) = grep { $_->{code} eq 'HK-WK-OATS' } @Comserv::Util::HealthKitchen::WeekPlan::RECIPES;
is $PS->spec_for_template($oat_t)->{kind}, 'overnight', 'oats template is overnight';
my ($soup) = grep { $_->{code} eq 'HK-WK-SOUP' } @Comserv::Util::HealthKitchen::WeekPlan::RECIPES;
is $PS->spec_for_template($soup)->{minutes}, 25, 'soup template has a prep lead';
my ($morn) = grep { $_->{code} eq 'MISSING' } @Comserv::Util::HealthKitchen::WeekPlan::RECIPES;
ok !$PS->spec_for_template($morn), 'no template, no prep';

is $PS->note_tag( '2026-11-27', 'breakfast' ), 'hk_prep_for:2026-11-27:breakfast', 'prep row tag';
ok !$PS->place( $oats, 'tomorrow', '10:00' ), 'bad date refused';
ok !$PS->shift_date('nope', -1), 'bad shift refused';

done_testing;
