use strict; use warnings; use lib 'lib', 't/lib';
use Test::More;
use HKFake;
use DateTime;
use Comserv::Util::HealthKitchen::SlotApi;
use Comserv::Util::HealthKitchen::IntakeSite;
use Comserv::Util::UserPreferences;
use Comserv::Util::AppTime;
use Comserv::Util::AccessCheck;
my $SA = 'Comserv::Util::HealthKitchen::SlotApi';
my $IS = 'Comserv::Util::HealthKitchen::IntakeSite';
no warnings 'redefine', 'once';
local *Comserv::Util::UserPreferences::get = sub { undef };
my $NOW = DateTime->new( year => 2026, month => 11, day => 28, hour => 9, minute => 30 );
local *Comserv::Util::AppTime::now_user_dt = sub { $NOW->clone };
local *Comserv::Util::AppTime::today_ymd_for = sub { '2026-11-28' };
# Site access: user 178 has a role on 'Shanta' only; user 1 is a global admin.
local *Comserv::Util::AccessCheck::stored_roles = sub { $_[2] == 1 ? ['admin'] : ['normal'] };
local *Comserv::Util::AccessCheck::site_roles = sub { ( $_[2] == 178 && $_[3] eq 'Shanta' ) ? ['normal'] : [] };

%HKFake::DB = (
    Site => [ map { HKFake::Row->new( id => $_->[0], name => $_->[1] ) } [ 1, 'CSC' ], [ 2, 'Shanta' ], [ 3, 'ENCY' ] ],
    Recipe => [], 'HealthKitchen::MealPlanEntry' => [], 'HealthKitchen::IntakeLog' => [],
);
my $log = $HKFake::DB{'HealthKitchen::IntakeLog'};
my $c = HKFake::C->new( session => { user_id => 178, username => 'Shanta' }, stash => { SiteName => 'CSC' } );

# --- site resolution
is $IS->resolve( $c, 'Shanta' ), 'Shanta', 'site the user has a role on is honoured';
is $IS->resolve( $c, 'ENCY' ),   'CSC',    'site without access -> current site';
is $IS->resolve( $c, 'Nope' ),   'CSC',    'unknown site -> current site';
is $IS->resolve( $c, 'none' ),   'CSC',    'no-rights site -> current site';
is $IS->resolve( $c, 'a/b' ),    'CSC',    'malformed -> current site';
is $IS->resolve( $c, undef ),    'CSC',    'missing -> current site';
is $IS->resolve( HKFake::C->new( session => { user_id => 1, username => 'a' }, stash => { SiteName => 'CSC' } ), 'ENCY' ), 'ENCY', 'global admin: any real site';
$IS->with_site( $c, 'Shanta', sub { is $c->stash->{SiteName}, 'Shanta', 'with_site lends the site' } );
is $c->stash->{SiteName}, 'CSC', '... and restores it';

# --- validation
my $r = $SA->apply( $c, { slot => 'breakfast', verb => 'nope' } );
is_deeply [ $r->{status}, $r->{body}{code}, $r->{body}{ok} ], [ 400, 'bad_request', 0 ], 'bad verb';
$r = $SA->apply( $c, { slot => 'Bad Key', verb => 'start' } );
is $r->{status}, 400, 'bad slot key';
$r = $SA->apply( $c, { slot => 'nope_slot', verb => 'start' } );
is $r->{body}{code}, 'unknown_slot', 'unknown slot';
$r = $SA->apply( $c, { slot => 'plate_1000', verb => 'stop' } );
is $r->{body}{code}, 'not_started', 'stop before start';

# --- My day keys + sitename
for my $k (qw(first_drink breakfast plate_1000 plate_1700 happy_hour coffee_1 supper)) {
    $r = $SA->apply( $c, { slot => $k, verb => 'start', sitename => 'Shanta' } );
    ok $r->{status} == 200 && $r->{body}{ok} && !$r->{body}{already}, "start $k ok";
}
my ($row) = grep { $_->{slot_key} eq 'first_drink' } @$log;
is_deeply [ @$row{qw(user_id sitename log_date kind started_at)} ], [ 178, 'Shanta', '2026-11-28', 'drink', '2026-11-28 09:30:00' ], 'row carries the todo site and the right kind';
is( ( grep { $_->{slot_key} eq 'plate_1700' } @$log )[0]{kind}, 'meal', 'plate is a meal' );
$row->{started_at} = $NOW->clone;                 # DBIC would inflate
$r = $SA->apply( $c, { slot => 'first_drink', verb => 'start', sitename => 'Shanta' } );
ok $r->{body}{already}, 'second start: already, no new row';
is scalar( grep { $_->{slot_key} eq 'first_drink' } @$log ), 1, 'one row only';
$NOW->add( minutes => 7 );
$r = $SA->apply( $c, { slot => 'first_drink', action => 'done', sitename => 'Shanta' } );
ok $r->{body}{ok} && !$r->{body}{already}, 'done closes the open row (action alias works)';
is $row->{duration_min}, 7, 'duration';
$r = $SA->apply( $c, { slot => 'first_drink', verb => 'done', sitename => 'Shanta' } );
ok $r->{body}{already}, 'done again: already, nothing logged twice';
is scalar( grep { $_->{slot_key} eq 'first_drink' } @$log ), 1, 'still one row';
is $c->stash->{SiteName}, 'CSC', 'stash site restored after apply';
is_deeply [ @{ $r->{body}{slot} }{qw(key started done)} ], [ 'first_drink', undef, 1 ], 'reply carries the slot state (no card needed)';

# --- site not allowed -> current site
$SA->apply( $c, { slot => 'happy_hour', verb => 'done', sitename => 'ENCY' } );
my ($hh) = grep { $_->{slot_key} eq 'happy_hour' && $_->{ended_at} } @$log;
is $hh->{sitename}, 'CSC', 'sitename the user cannot access falls back to the session site' if $hh;
done_testing;
